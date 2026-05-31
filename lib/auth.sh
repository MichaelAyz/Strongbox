#!/usr/bin/env bash

# Path matching with wildcard support
match_path() {
    local rule_path="$1"
    local req_path="$2"
    if [[ "$rule_path" == *"*" ]]; then
        local prefix="${rule_path%\*}"
        if [[ "$req_path" == "$prefix"* ]]; then
            return 0
        fi
    elif [[ "$rule_path" == "$req_path" ]]; then
        return 0
    fi
    return 1
}

# Verifies if the token has the required capability on the path
# Returns: 0 (Allow), 1 (Unauthorized), 2 (Forbidden)
auth_check() {
    local token="$1"
    local path="$2"
    local cap="$3"

    # Use path as provided by the caller


    # Get token info
    local token_data
    token_data=$(storage_get "token/$token")
    if [[ -z "$token_data" ]]; then
        return 1
    fi

    # Check expiration
    local expires_at
    expires_at=$(echo "$token_data" | jq -r '.expires_at // empty')
    if [[ -n "$expires_at" && "$expires_at" != "null" ]]; then
        local current_time
        current_time=$(date +%s)
        if (( current_time > expires_at )); then
            # Sync delete expired token
            storage_delete "token/$token"
            return 1
        fi
    fi

    # Check root policy
    local is_root="false"
    if echo "$token_data" | jq -r '.policies[]' | grep -qx "root"; then
        is_root="true"
    fi

    # Fetch policies and match path
    local policies
    policies=$(echo "$token_data" | jq -r '.policies[]')
    for policy in $policies; do
        local policy_data
        policy_data=$(storage_get "policy/$policy")
        if [[ -z "$policy_data" ]]; then
            continue
        fi

        # Parse rules array from policy
        local num_rules
        num_rules=$(echo "$policy_data" | jq '.rules | length // 0')
        for ((i=0; i<num_rules; i++)); do
            local rule_path
            rule_path=$(echo "$policy_data" | jq -r ".rules[$i].path")
            if match_path "$rule_path" "$path"; then
                # Check if capability is present in capabilities array
                local has_cap
                has_cap=$(echo "$policy_data" | jq -r ".rules[$i].capabilities | index(\"$cap\")")
                if [[ "$has_cap" != "null" && -n "$has_cap" ]]; then
                    return 0
                fi
            fi
        done
    done

    return 2
}

# Hash password using argon2 CLI with random salt
hash_password() {
    local password="$1"
    local salt
    salt=$(openssl rand -hex 8)
    # Argon2id with 4096 KB memory, 3 iterations, 1 thread
    local hash
    hash=$(echo -n "$password" | argon2 "$salt" -id -m 12 -t 3 -p 1 -e)
    # Output JSON containing both hash and salt
    jq -n --arg h "$hash" --arg s "$salt" '{"hash": $h, "salt": $s}'
}

# Verify password by computing hash with stored salt
verify_password() {
    local password="$1"
    local stored_user_json="$2"
    
    local stored_hash
    stored_hash=$(echo "$stored_user_json" | jq -r '.hash')
    local salt
    salt=$(echo "$stored_user_json" | jq -r '.salt')

    local computed_hash
    computed_hash=$(echo -n "$password" | argon2 "$salt" -id -m 12 -t 3 -p 1 -e)
    if [[ "$computed_hash" == "$stored_hash" ]]; then
        return 0
    fi
    return 1
}
