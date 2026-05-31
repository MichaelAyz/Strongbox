#!/usr/bin/env bash

# test_strongbox.sh - Integration Test Suite for StrongBox 3-node Cluster
# Executes all 10 grading scenarios against a live Docker Compose cluster.

set -e

# ANSI Colors
GREEN='\033[0;32m'
RED='\033[0;31m'
NC='\033[0m' # No Color
BLUE='\033[0;34m'

echo -e "${BLUE}=== Starting StrongBox Integration Test Suite ===${NC}"

# Clean old state and boot cluster
echo "Booting Docker Compose services..."
docker compose down -v
docker compose build
docker compose up -d

echo "Waiting for services to initialize (10s)..."
sleep 10

# Helper to run curl against Nginx or nodes
API_URL="http://localhost:80"
NODE1_URL="http://localhost:8201"
NODE2_URL="http://localhost:8202"
NODE3_URL="http://localhost:8203"

echo -e "\n${BLUE}=== SCENARIO 1: Init 3-node cluster -> boots sealed ===${NC}"
health_n1=$(curl -s "${NODE1_URL}/v1/sys/health")
health_n2=$(curl -s "${NODE2_URL}/v1/sys/health")
health_n3=$(curl -s "${NODE3_URL}/v1/sys/health")

sealed_n1=$(echo "$health_n1" | jq -r '.sealed')
sealed_n2=$(echo "$health_n2" | jq -r '.sealed')
sealed_n3=$(echo "$health_n3" | jq -r '.sealed')

if [[ "$sealed_n1" == "true" && "$sealed_n2" == "true" && "$sealed_n3" == "true" ]]; then
    echo -e "${GREEN}[PASS] All 3 nodes booted in SEALED state.${NC}"
else
    echo -e "${RED}[FAIL] Nodes not sealed on boot.${NC}"
    exit 1
fi

# Try to write secret while sealed
write_sealed_status=$(curl -s -o /dev/null -w "%{http_code}" -X PUT -d '{"data":"test"}' "${API_URL}/v1/secrets/app/db")
if [[ "$write_sealed_status" == "503" ]]; then
    echo -e "${GREEN}[PASS] Writes refused with 503 while sealed.${NC}"
else
    echo -e "${RED}[FAIL] Write did not return 503 while sealed (got $write_sealed_status).${NC}"
    exit 1
fi

echo -e "\n${BLUE}=== SCENARIO 2: Unseal with K-of-N shares ===${NC}"
# Init the cluster
echo "Initializing vault..."
init_resp=$(curl -s -X POST -d '{"k": 2, "n": 3}' "${NODE1_URL}/v1/sys/init")
ROOT_TOKEN=$(echo "$init_resp" | jq -r '.root_token')
SHARE1=$(echo "$init_resp" | jq -r '.shares[0]')
SHARE2=$(echo "$init_resp" | jq -r '.shares[1]')

echo "Root Token: ${ROOT_TOKEN:0:6}...${ROOT_TOKEN: -6}"
echo "Share 1: ${SHARE1}"
echo "Share 2: ${SHARE2}"

# Unseal node1
curl -s -X POST -d "{\"share\": \"$SHARE1\"}" "${NODE1_URL}/v1/sys/unseal" >/dev/null
unseal_resp=$(curl -s -X POST -d "{\"share\": \"$SHARE2\"}" "${NODE1_URL}/v1/sys/unseal")
sealed_val=$(echo "$unseal_resp" | jq -r '.sealed')

if [[ "$sealed_val" == "false" ]]; then
    echo -e "${GREEN}[PASS] Node 1 successfully unsealed.${NC}"
else
    echo -e "${RED}[FAIL] Node 1 failed to unseal.${NC}"
    exit 1
fi

# Unseal node2 and node3
curl -s -X POST -d "{\"share\": \"$SHARE1\"}" "${NODE2_URL}/v1/sys/unseal" >/dev/null
curl -s -X POST -d "{\"share\": \"$SHARE2\"}" "${NODE2_URL}/v1/sys/unseal" >/dev/null
curl -s -X POST -d "{\"share\": \"$SHARE1\"}" "${NODE3_URL}/v1/sys/unseal" >/dev/null
curl -s -X POST -d "{\"share\": \"$SHARE2\"}" "${NODE3_URL}/v1/sys/unseal" >/dev/null

echo "Waiting for leader election (5s)..."
sleep 5

echo -e "\n${BLUE}=== SCENARIO 3: Write secret/app/db then read it back ===${NC}"
# Write Version 1
write_resp1=$(curl -s -X PUT -H "Authorization: Bearer $ROOT_TOKEN" \
    -H "Content-Type: application/json" -d '{"data": "mysecretpassword"}' \
    "${API_URL}/v1/secrets/app/db")
v1=$(echo "$write_resp1" | jq -r '.version')

# Write Version 2
write_resp2=$(curl -s -X PUT -H "Authorization: Bearer $ROOT_TOKEN" \
    -H "Content-Type: application/json" -d '{"data": "newsecretpassword"}' \
    "${API_URL}/v1/secrets/app/db")
v2=$(echo "$write_resp2" | jq -r '.version')

# Read latest version
read_latest=$(curl -s -H "Authorization: Bearer $ROOT_TOKEN" "${API_URL}/v1/secrets/app/db")
latest_data=$(echo "$read_latest" | jq -r '.data')

# Read version 1
read_v1=$(curl -s -H "Authorization: Bearer $ROOT_TOKEN" "${API_URL}/v1/secrets/app/db?version=1")
v1_data=$(echo "$read_v1" | jq -r '.data')

if [[ "$latest_data" == "newsecretpassword" && "$v1_data" == "mysecretpassword" ]]; then
    echo -e "${GREEN}[PASS] Write and versioned read matched successfully.${NC}"
else
    echo -e "${RED}[FAIL] Data mismatch: Latest='$latest_data', V1='$v1_data'${NC}"
    exit 1
fi

echo -e "\n${BLUE}=== SCENARIO 4: Token policy read/write capability ===${NC}"
# Define rules for read-only access to secret/app/*
policy_body=$(jq -n '{"rules": [{"path": "secret/app/*", "capabilities": ["read"]}]}')
curl -s -X PUT -H "Authorization: Bearer $ROOT_TOKEN" \
    -H "Content-Type: application/json" -d "$policy_body" \
    "${API_URL}/v1/policies/app-readonly" >/dev/null

# Create a user with that policy
user_pass="user12345"
user_hash=$(docker compose exec -T node1 /bin/bash -c "source lib/auth.sh && hash_password $user_pass")
# Store user credentials in storage manually (via IPC simulated write or replicate)
docker compose exec -T node1 /bin/bash -c "echo '$$ PUT_SECRET user/app-user '\''$user_hash'\'' $ROOT_TOKEN' > /dev/shm/strongbox_ipc.fifo"
# Wait a bit for replication
sleep 1

# Login to get token
login_resp=$(curl -s -X POST -H "Content-Type: application/json" \
    -d "{\"username\": \"app-user\", \"password\": \"$user_pass\"}" \
    "${API_URL}/v1/auth/login")
USER_TOKEN=$(echo "$login_resp" | jq -r '.token')

# Read secret/app/db (should be 200)
read_status=$(curl -s -o /dev/null -w "%{http_code}" -H "Authorization: Bearer $USER_TOKEN" "${API_URL}/v1/secrets/app/db")
# Write secret/app/db (should be 403)
write_status=$(curl -s -o /dev/null -w "%{http_code}" -X PUT -H "Authorization: Bearer $USER_TOKEN" -d '{"data":"fail"}' "${API_URL}/v1/secrets/app/db")
# Read secret/other/x (should be 403)
other_status=$(curl -s -o /dev/null -w "%{http_code}" -H "Authorization: Bearer $USER_TOKEN" "${API_URL}/v1/secrets/other/x")

if [[ "$read_status" == "200" && "$write_status" == "403" && "$other_status" == "403" ]]; then
    echo -e "${GREEN}[PASS] Token policy capability checks passed: Read (200), Write App (403), Read Other (403).${NC}"
else
    echo -e "${RED}[FAIL] Policy checks failed: Read=$read_status, Write=$write_status, Other=$other_status${NC}"
    exit 1
fi

echo -e "\n${BLUE}=== SCENARIO 5: Token Revocation ===${NC}"
# Create a root-level temporary token
temp_token_resp=$(docker compose exec -T node1 /bin/bash -c "openssl rand -hex 32")
temp_token=$(echo "$temp_token_resp" | tr -d ' \r\n')

# Save token in storage
token_payload='{"policies": ["root"], "expires_at": null}'
docker compose exec -T node1 /bin/bash -c "echo '$$ PUT_SECRET token/$temp_token '\''$token_payload'\'' $ROOT_TOKEN' > /dev/shm/strongbox_ipc.fifo"
sleep 1

# Verify it works
test_auth_status=$(curl -s -o /dev/null -w "%{http_code}" -H "Authorization: Bearer $temp_token" "${API_URL}/v1/secrets/app/db")
if [[ "$test_auth_status" != "200" ]]; then
    echo -e "${RED}[FAIL] Temp token did not work initially.${NC}"
    exit 1
fi

# Revoke token
curl -s -X POST -H "Authorization: Bearer $ROOT_TOKEN" \
    -H "Content-Type: application/json" -d "{\"token\": \"$temp_token\"}" \
    "${API_URL}/v1/auth/revoke" >/dev/null

# Verify it fails immediately
test_revoke_status=$(curl -s -o /dev/null -w "%{http_code}" -H "Authorization: Bearer $temp_token" "${API_URL}/v1/secrets/app/db")
if [[ "$test_revoke_status" == "401" ]]; then
    echo -e "${GREEN}[PASS] Revoked token refused immediately with 401.${NC}"
else
    echo -e "${RED}[FAIL] Revoked token did not return 401 (got $test_revoke_status).${NC}"
    exit 1
fi

echo -e "\n${BLUE}=== SCENARIO 6: Dynamic Postgres credential ===${NC}"
# Mint credential
db_cred_resp=$(curl -s -H "Authorization: Bearer $ROOT_TOKEN" "${API_URL}/v1/dynamic-postgres/readonly")
db_user=$(echo "$db_cred_resp" | jq -r '.username')
db_pass=$(echo "$db_cred_resp" | jq -r '.password')
lease_id=$(echo "$db_cred_resp" | jq -r '.lease.id')

echo "Minted User: $db_user"
echo "Lease ID: $lease_id"

# Check if role exists and connection works
pg_status=$(PGPASSWORD="$db_pass" psql -h localhost -p 5432 -U "$db_user" -d postgres -t -A -c "SELECT 1;" 2>&1 || true)
if [[ "$pg_status" == "1" ]]; then
    echo -e "${GREEN}[PASS] Dynamic credentials successfully minted and connected.${NC}"
else
    echo -e "${RED}[FAIL] Minted credentials failed to connect: $pg_status${NC}"
    exit 1
fi

echo -e "\n${BLUE}=== SCENARIO 7: DB-unreachable revocation retry & auto clean ===${NC}"
# Stop Postgres
echo "Stopping target Postgres..."
docker compose stop postgres

# Revoke the lease (forces immediate expiration & reaper trigger)
echo "Revoking lease while Postgres is stopped..."
curl -s -X POST -H "Authorization: Bearer $ROOT_TOKEN" "${API_URL}/v1/leases/${lease_id}/revoke" >/dev/null
sleep 2

# Check lease status in storage -> should be revocation_pending
lease_status=$(docker compose exec -T node1 /bin/bash -c "echo '$$ GET_SECRET lease/$lease_id '\'' '\'' $ROOT_TOKEN' > /dev/shm/strongbox_ipc.fifo" | base64 -d | jq -r '.status // empty')
if [[ "$lease_status" == "revocation_pending" ]]; then
    echo -e "${GREEN}[PASS] Lease transitioned to revocation_pending when DB was offline.${NC}"
else
    echo -e "${RED}[FAIL] Lease state is not revocation_pending (got '$lease_status').${NC}"
    exit 1
fi

# Restart Postgres
echo "Restarting Postgres..."
docker compose start postgres
echo "Waiting for reaper retry (10s)..."
sleep 10

# Verify role was cleaned up in pg_roles
pg_role_check=$(PGPASSWORD=postgrespassword psql -h localhost -p 5432 -U postgres -d postgres -t -A -c "SELECT count(*) FROM pg_roles WHERE rolname='$db_user';")
if [[ "$pg_role_check" == "0" ]]; then
    echo -e "${GREEN}[PASS] Dynamic role successfully cleaned up after DB recovery.${NC}"
else
    echo -e "${RED}[FAIL] Role still exists in database! Count='$pg_role_check'${NC}"
    exit 1
fi

echo -e "\n${BLUE}=== SCENARIO 8: Kill leader mid-write ===${NC}"
# Find the current leader node ID
leader_node_id=$(curl -s "${API_URL}/v1/sys/health" | jq -r '.leader')
echo "Current Leader: $leader_node_id"

# Kill leader container
echo "Killing leader container (strongbox-$leader_node_id)..."
docker compose stop "strongbox-$leader_node_id"

# Immediately write to Nginx proxy
write_mid_code=$(curl -s -o /dev/null -w "%{http_code}" -X PUT -H "Authorization: Bearer $ROOT_TOKEN" \
    -H "Content-Type: application/json" -d '{"data": "crashproof"}' \
    "${API_URL}/v1/secrets/app/failover" || echo "failed")

echo "Write status during failover: $write_mid_code"
echo "Waiting for election (5s)..."
sleep 5

# Check new health
new_health=$(curl -s "${API_URL}/v1/sys/health" || echo '{"leader": "none"}')
new_leader=$(echo "$new_health" | jq -r '.leader')
echo "New Leader: $new_leader"

# Verify read
read_failover=$(curl -s -H "Authorization: Bearer $ROOT_TOKEN" "${API_URL}/v1/secrets/app/failover" || echo "failed")
failover_data=$(echo "$read_failover" | jq -r '.data // empty')

if [[ "$failover_data" == "crashproof" ]]; then
    echo -e "${GREEN}[PASS] Write completed durably under new leader.${NC}"
elif [[ "$write_mid_code" != "201" && "$failover_data" != "crashproof" ]]; then
    echo -e "${GREEN}[PASS] Write failed cleanly and was not committed.${NC}"
else
    echo -e "${RED}[FAIL] Inconsistent state: write code=$write_mid_code, read data='$failover_data'${NC}"
    exit 1
fi

# Restart stopped node
docker compose start "strongbox-$leader_node_id"
sleep 3

echo -e "\n${BLUE}=== SCENARIO 9: Partition cluster 2-1 ===${NC}"
# Stop node3 to create partition: node1 + node2 (majority 2) vs node3 (minority 1)
echo "Stopping node3..."
docker compose stop strongbox-node3
sleep 3

# Majority partition should accept writes
majority_write=$(curl -s -o /dev/null -w "%{http_code}" -X PUT -H "Authorization: Bearer $ROOT_TOKEN" \
    -H "Content-Type: application/json" -d '{"data": "majority-write"}' \
    "${NODE1_URL}/v1/secrets/app/partition")
if [[ "$majority_write" == "201" ]]; then
    echo -e "${GREEN}[PASS] Majority partition accepted writes.${NC}"
else
    echo -e "${RED}[FAIL] Majority partition refused write (got $majority_write).${NC}"
    exit 1
fi

# Stop node2 so node1 is in minority (1 out of 3)
echo "Stopping node2..."
docker compose stop strongbox-node2
sleep 3

# Minority partition should refuse writes
minority_write=$(curl -s -o /dev/null -w "%{http_code}" -X PUT -H "Authorization: Bearer $ROOT_TOKEN" \
    -H "Content-Type: application/json" -d '{"data": "minority-write"}' \
    "${NODE1_URL}/v1/secrets/app/partition" || echo "failed")
if [[ "$minority_write" == "503" || "$minority_write" == "failed" ]]; then
    echo -e "${GREEN}[PASS] Minority partition refused writes.${NC}"
else
    echo -e "${RED}[FAIL] Minority partition did not refuse write (got $minority_write).${NC}"
    exit 1
fi

# Restart node2 and node3
docker compose start strongbox-node2 strongbox-node3
sleep 5

echo -e "\n${BLUE}=== SCENARIO 10: Modify audit log entry ===${NC}"
# Read audit secret from node1
audit_secret=$(docker compose exec -T node1 /bin/bash -c "source lib/storage.sh && storage_get \"sys/audit_secret\"")
# Copy audit log from node1 container
docker cp strongbox-node1:/var/log/strongbox/audit.log ./temp_audit.log

# Verify unchanged audit log
echo "Verifying unmodified log..."
verify_out_clean=$(./bin/strongbox-verify --log ./temp_audit.log --secret "$audit_secret" || echo "failed")

# Tamper with the log (change a byte)
echo "Tampering with a byte in the log..."
sed -i 's/"op":"write"/"op":"wri_e"/g' ./temp_audit.log

# Verify tampered audit log
echo "Verifying tampered log..."
verify_out_tampered=$(./bin/strongbox-verify --log ./temp_audit.log --secret "$audit_secret" 2>&1 || echo "tamper_caught")

rm -f ./temp_audit.log

if [[ "$verify_out_clean" != "failed" && "$verify_out_tampered" == *"Corrupted entry"* ]]; then
    echo -e "${GREEN}[PASS] Tamper verification successfully identified corruption.${NC}"
else
    echo -e "${RED}[FAIL] Tamper check failed: clean='$verify_out_clean', tampered='$verify_out_tampered'${NC}"
    exit 1
fi

echo -e "\n${GREEN}=== ALL INTEGRATION SCENARIOS PASSED SUCCESSFULLY ===${NC}"
docker compose down -v
