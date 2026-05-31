#!/usr/bin/env bash

# Consensus state variables (maintained in-memory by the daemon)
declare -g CURRENT_TERM=0
declare -g VOTED_FOR=""
declare -g STATE="follower"
declare -g LEADER_ID=""
declare -g LAST_HEARTBEAT_TIME=0
declare -g ELECTION_TIMEOUT=1500
declare -g PEERS=()
declare -g NODE_ID=""
declare -g VOTE_COUNT=0

# Reset election timeout to a random value between 1500ms and 3000ms
reset_election_timeout() {
    local rand
    rand=$((1500 + RANDOM % 1500))
    ELECTION_TIMEOUT=$rand
    LAST_HEARTBEAT_TIME=$(date +%s%3N)
}

# Check if election timeout has expired
check_election_timeout() {
    if [[ "$STATE" == "leader" ]]; then
        return 1
    fi
    local now
    now=$(date +%s%3N)
    local diff=$((now - LAST_HEARTBEAT_TIME))
    if (( diff > ELECTION_TIMEOUT )); then
        return 0
    fi
    return 1
}

# Broadcast votes in the background to avoid blocking the daemon
broadcast_vote_request() {
    local term="$1"
    local candidate_id="$2"
    local reply_fifo="$3"

    for peer in "${PEERS[@]}"; do
        (
            # Send vote request with a timeout
            local resp
            resp=$(curl -s -m 1 -X POST -H "Content-Type: application/json" \
                -d "{\"term\": $term, \"candidate_id\": \"$candidate_id\"}" \
                "${peer}/v1/sys/consensus/request_vote")
            
            if [[ -n "$resp" ]]; then
                local vote_granted
                vote_granted=$(echo "$resp" | jq -r '.vote_granted // false')
                local peer_term
                peer_term=$(echo "$resp" | jq -r '.term // 0')
                echo "VOTE_RESPONSE $peer $peer_term $vote_granted" > "$reply_fifo"
            fi
        ) &
    done
}

# Broadcast heartbeat to peers
broadcast_heartbeat() {
    local term="$1"
    local leader_id="$2"
    local reply_fifo="$3"

    for peer in "${PEERS[@]}"; do
        (
            local resp
            resp=$(curl -s -m 1 -X POST -H "Content-Type: application/json" \
                -d "{\"term\": $term, \"leader_id\": \"$leader_id\"}" \
                "${peer}/v1/sys/consensus/heartbeat")
            
            if [[ -n "$resp" ]]; then
                local peer_term
                peer_term=$(echo "$resp" | jq -r '.term // 0')
                local success
                success=$(echo "$resp" | jq -r '.success // false')
                if [[ "$success" == "false" && "$peer_term" -gt "$term" ]]; then
                    echo "HEARTBEAT_STEP_DOWN $peer_term" > "$reply_fifo"
                fi
            fi
        ) &
    done
}

# Replicate storage write to peers synchronously
replicate_write() {
    local op="$1"
    local key="$2"
    local val="$3"

    local success_count=1 # Count ourselves
    local needed_success=2 # Majority of 3 nodes is 2

    # Peers list may be empty during partition; quorum check below handles it

    # Prepare payload
    local payload
    payload=$(jq -n --arg op "$op" --arg k "$key" --arg v "$val" --arg term "$CURRENT_TERM" --arg leader "$NODE_ID" \
        '{"op": $op, "key": $k, "value": $v, "term": ($term|tonumber), "leader_id": $leader}')

    # Send to all peers synchronously in parallel
    local temp_dir
    temp_dir=$(mktemp -d -p /dev/shm)
    local idx=0
    for peer in "${PEERS[@]}"; do
        (
            local http_code
            http_code=$(curl -s -o "${temp_dir}/${idx}.out" -w "%{http_code}" -m 1 -X POST \
                -H "Content-Type: application/json" -d "$payload" \
                "${peer}/v1/sys/consensus/replicate")
            if [[ "$http_code" == "200" ]]; then
                touch "${temp_dir}/${idx}.ok"
            fi
        ) &
        ((idx++))
    done

    wait # Wait for all background requests to finish

    # Count successes
    for ((i=0; i<idx; i++)); do
        if [[ -f "${temp_dir}/${i}.ok" ]]; then
            ((success_count++))
        fi
    done
    rm -rf "$temp_dir"

    if (( success_count >= needed_success )); then
        return 0 # Quorum success
    else
        return 1 # Quorum failed
    fi
}
