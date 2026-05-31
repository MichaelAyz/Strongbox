#!/usr/bin/env bash

# In-memory storage interface using Bash associative arrays
declare -g -A STORAGE

storage_put() {
    local key="$1"
    local value="$2"
    STORAGE["$key"]="$value"
}

storage_get() {
    local key="$1"
    if [[ -n "${STORAGE["$key"]+x}" ]]; then
        echo -n "${STORAGE["$key"]}"
    fi
}

storage_delete() {
    local key="$1"
    unset "STORAGE[$key]"
}

# Lists all keys starting with prefix
storage_list() {
    local prefix="$1"
    for key in "${!STORAGE[@]}"; do
        if [[ "$key" == "$prefix"* ]]; then
            echo "$key"
        fi
    done
}

# Dumps all stored data as base64 key-value lines for easy IPC/Sync
storage_dump() {
    for k in "${!STORAGE[@]}"; do
        local val="${STORAGE[$k]}"
        local k_b64
        k_b64=$(echo -n "$k" | base64 -w0)
        local val_b64
        val_b64=$(echo -n "$val" | base64 -w0)
        echo "${k_b64}:${val_b64}"
    done
}

# Loads dumped data into STORAGE, clearing existing first
storage_load() {
    local data="$1"
    # Clear current STORAGE
    for k in "${!STORAGE[@]}"; do
        unset "STORAGE[$k]"
    done

    while read -r line; do
        if [[ -z "$line" ]]; then continue; fi
        local k_b64="${line%%:*}"
        local val_b64="${line#*:}"
        local k
        k=$(echo -n "$k_b64" | base64 -d)
        local val
        val=$(echo -n "$val_b64" | base64 -d)
        STORAGE["$k"]="$val"
    done <<< "$data"
}
