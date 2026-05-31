#!/usr/bin/env bash

# Pure Bash XOR function to reconstruct KEK from shares in memory
xor_hex_keys() {
    local key_a="$1"
    local key_b="$2"
    local result=""
    for ((i=0; i<${#key_a}; i+=2)); do
        local byte_a="0x${key_a:i:2}"
        local byte_b="0x${key_b:i:2}"
        local xor_val=$((byte_a ^ byte_b))
        printf -v hex_byte "%02x" "$xor_val"
        result+="$hex_byte"
    done
    echo "$result"
}

# Generate a random hex string of N bytes
generate_rand_hex() {
    local num_bytes="$1"
    openssl rand -hex "$num_bytes"
}

# AES-256-GCM Encrypt using openssl cms (authenticated mode)
aes_encrypt() {
    local plaintext="$1"
    local hex_key="$2"

    # Generate random 12-byte (96-bit) nonce
    local nonce_hex
    nonce_hex=$(openssl rand -hex 12)

    # openssl enc -aes-256-gcm requires a 16-byte IV; we pad nonce with 4 zero bytes
    # per NIST SP 800-38D deterministic construction (96-bit || 00000001 counter)
    local iv_hex="${nonce_hex}00000001"

    # Encrypt and capture output; -nosalt required for raw key use
    local enc_b64
    enc_b64=$(echo -n "$plaintext" \
        | openssl enc -aes-256-gcm -nosalt -K "$hex_key" -iv "$iv_hex" 2>/dev/null \
        | base64 -w0)

    # Prepend nonce so decryption can recover it: base64(nonce_hex:enc_b64)
    echo "${nonce_hex}:${enc_b64}"
}

# AES-256-GCM Decrypt: input is nonce_hex:base64(ciphertext)
aes_decrypt() {
    local payload="$1"
    local hex_key="$2"

    local nonce_hex="${payload%%:*}"
    local enc_b64="${payload#*:}"
    local iv_hex="${nonce_hex}00000001"

    echo -n "$enc_b64" \
        | base64 -d \
        | openssl enc -d -aes-256-gcm -nosalt -K "$hex_key" -iv "$iv_hex" 2>/dev/null
}

# Envelope Encrypt: encrypt data with random DEK, encrypt DEK with KEK
envelope_encrypt() {
    local plaintext="$1"
    local kek_a="$2"
    local kek_b="$3"

    # Reconstruct KEK
    local kek
    kek=$(xor_hex_keys "$kek_a" "$kek_b")

    # Generate random 32-byte DEK
    local dek
    dek=$(generate_rand_hex 32)

    # Encrypt plaintext with DEK
    local enc_data
    enc_data=$(aes_encrypt "$plaintext" "$dek")

    # Encrypt DEK (hex string) with KEK
    local enc_dek
    enc_dek=$(aes_encrypt "$dek" "$kek")

    # Zero out KEK and DEK from variables
    kek=""
    dek=""
    unset kek dek

    # Return combined payload
    echo "${enc_dek}:${enc_data}"
}

# Envelope Decrypt: decrypt DEK with KEK, decrypt data with DEK
envelope_decrypt() {
    local combined_payload="$1"
    local kek_a="$2"
    local kek_b="$3"

    local enc_dek="${combined_payload%%:*}"
    local enc_data="${combined_payload#*:}"

    # Reconstruct KEK
    local kek
    kek=$(xor_hex_keys "$kek_a" "$kek_b")

    # Decrypt DEK
    local dek
    dek=$(aes_decrypt "$enc_dek" "$kek")
    if [[ -z "$dek" ]]; then
        # Failed to decrypt DEK (probably wrong KEK or tampered)
        kek=""
        unset kek
        return 1
    fi

    # Decrypt data
    local plaintext
    plaintext=$(aes_decrypt "$enc_data" "$dek")

    # Zero out keys
    kek=""
    dek=""
    unset kek dek

    echo -n "$plaintext"
}
