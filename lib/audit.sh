#!/usr/bin/env bash

audit_log_event() {
    local token="$1"
    local op="$2"
    local path="$3"

    local log_file
    if [[ -f /dev/shm/config.json ]]; then
        log_file=$(jq -r '.audit_log // "/var/log/strongbox/audit.log"' /dev/shm/config.json)
    else
        log_file="/var/log/strongbox/audit.log"
    fi
    
     local hmac_secret=""
    hmac_secret=$(storage_get "sys/audit_secret" 2>/dev/null)
    if [[ -z "$hmac_secret" ]]; then
        # Abort logging silently rather than using a wrong key that will break
        # chain verification. The daemon must write sys/audit_secret during INIT
        # before any other operation is processed.
        return 0
    fi

    # Ensure parent directory exists
    mkdir -p "$(dirname "$log_file")"

    local prev_hash="0000000000000000000000000000000000000000000000000000000000000000"
    if [[ -f "$log_file" ]]; then
        local last_line
        last_line=$(tail -n 1 "$log_file")
        if [[ -n "$last_line" ]]; then
            prev_hash=$(echo "$last_line" | jq -r '.hash // "0000000000000000000000000000000000000000000000000000000000000000"')
        fi
    fi

    local ts
    ts=$(date +%s)
    local token_masked=""
    if [[ -n "$token" ]]; then
        if (( ${#token} > 12 )); then
            token_masked="${token:0:6}...${token: -6}"
        else
            token_masked="$token"
        fi
    fi

    # Calculate HMAC
    local data="${ts}|${token_masked}|${op}|${path}|${prev_hash}"
    local hash
    hash=$(echo -n "$data" | openssl dgst -sha256 -hmac "$hmac_secret" | awk '{print $NF}')

    # Create JSON line
    local entry
    entry=$(jq -n \
        --argjson ts "$ts" \
        --arg token "$token_masked" \
        --arg op "$op" \
        --arg path "$path" \
        --arg prev_hash "$prev_hash" \
        --arg hash "$hash" \
        '{"ts": $ts, "token": $token, "op": $op, "path": $path, "prev_hash": $prev_hash, "hash": $hash}')

    echo "$entry" >> "$log_file"
}
