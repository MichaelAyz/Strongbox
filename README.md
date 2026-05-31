# StrongBox - Distributed Secrets Manager

StrongBox is a secure, distributed, and highly available secrets manager. It features envelope encryption, versioned secrets, policy-based authorization, synchronous token revocation, Shamir's K-of-N unseal, a dynamic PostgreSQL engine with automated lease reclamation, and a custom consensus protocol for leader election and write replication.

The core platform is implemented entirely in **Bash** using named pipes for IPC and standard cryptographic command-line tools (`openssl` and `argon2`). **Python** is used strictly for Galois Field $GF(2^8)$ mathematics in Shamir's Secret Sharing.

---

## Public URL & GitHub Repository
*   **Public Cluster URL:** `http://your-vps-ip-or-domain` *(Nginx reverse proxy)*
*   **GitHub Repository:** [https://github.com/your-username/your-repo-name](https://github.com/your-username/your-repo-name)

---

## System Architecture

Our architecture features:
1.  **Nginx Load Balancer:** Receives public client traffic, routes requests to active nodes, and handles TLS termination.
2.  **3-Node Cluster (Bash Daemons):** Each node runs a long-lived `strongbox` daemon. The daemon holds the in-memory database (`STORAGE` associative array) and the unseal key shares.
3.  **Unix IPC Pipes:** Since HTTP requests are handled by ephemeral subprocesses spawned by `socat`, they communicate with the main daemon using base64-encoded named-pipe IPC (`/dev/shm/strongbox_ipc.fifo`).
4.  **Target Database (PostgreSQL):** PostgreSQL instance used by the dynamic secrets engine to create and drop database roles on the fly.

![System Architecture](docs/architecture.png)

---

## Threat Model & Security Controls

For full details, see [docs/threat-model.md](docs/threat-model.md). Below is a summary of what StrongBox protects against and what is out of scope.

### What We Protect Against
*   **Plaintext Leakage at Rest:** Secrets are stored using **Envelope Encryption** (AES-256-GCM via `openssl cms`). Every secret has a unique Data Encryption Key (DEK) wrapped by the master Key Encryption Key (KEK).
*   **Memory Inspection (Heap Dumps):**
    *   Shamir SSS reconstruction buffers, shares, and raw master key are overwritten with `0` bytes in Python using `bytearray` buffers before process exit.
    *   The long-lived daemon stores the KEK in memory split into two XOR shares (`KEK_A` and `KEK_B`). The KEK is only combined in local variables during cryptographic calls and immediately unset.
*   **Replay and Session Attacks:** Server-side bearer tokens (>=32 bytes) are validated against the in-memory database on every request. Token revocation is synchronous and instantaneous.
*   **Audit Trail Alteration:** The audit log is secured by a **HMAC-SHA256 signature chain**. Changing a single byte in any entry invalidates the chain and is named by index during verification.
*   **Split-Brain and Minority Writes:** Writes are replicated synchronously. A leader in a minority partition cannot get ACKs from a majority and rejects writes with a 503 error.

### Out of Scope (Non-Goals)
*   **Root Access Compromise:** If an attacker gains root access to the host VPS, they can inspect kernel memory or Docker volumes.
*   **Timing Side-Channel Attacks:** While we use standard binaries, constant-time checks are not implemented for basic string routing.

---

## Leader Election & Consensus Protocol

### Overview
StrongBox implements a custom, Raft-inspired consensus protocol written in Bash. The cluster comprises 3 nodes (`node1`, `node2`, `node3`). The state machine tracks term numbers, voting records, and follower/candidate/leader states in-memory.

### Election Rules
1.  **Randomized Election Timeout:** Each follower node sets a randomized election timeout between `1500ms` and `3000ms`.
2.  **Transition to Candidate:** If a follower receives no heartbeat from a leader before the timeout, it transitions to `candidate`, increments its term, votes for itself, and broadcasts a `CON_REQUEST_VOTE` RPC to all peers.
3.  **Voting:** A node grants a vote to a candidate if:
    *   The candidate's term is greater than or equal to the node's term.
    *   The node has not voted for another candidate in that term.
4.  **Leader Transition:** If the candidate receives votes from a majority of nodes (at least 2 out of 3, including itself), it transitions to `leader` and immediately starts broadcasting heartbeats every `500ms`.
5.  **Step Down:** If a leader or candidate receives a heartbeat or vote request with a higher term, it immediately updates its term and steps down to `follower`.

### Partition Behavior (2-1 Split)
*   **Majority Partition (2 Nodes):** Can communicate and will successfully elect a new leader. Since a majority (2 nodes) is present, the leader can successfully replicate writes to the followers and will continue serving write requests.
*   **Minority Partition (1 Node):** If the old leader is isolated in a 1-node partition, it will attempt to replicate writes to its peers. Since it receives 0 successful ACKs from peers, it fails to achieve quorum (needs at least 2 nodes) and refuses all writes, returning a `503 Service Unavailable / Quorum Lost` error. The minority follower node will timeout, transition to candidate, but will never obtain the majority votes needed to become leader.

---

## DB-Unreachable Revocation Behavior

When a dynamic secret lease expires, the leader triggers a background revocation process:
1.  **Teardown Attempt:** The leader attempts to connect to the target PostgreSQL instance and run the configured SQL statements to revoke privileges and drop the role.
2.  **Failure & Retries:** If PostgreSQL is offline or unreachable, the leader:
    *   Marks the lease status as `revocation_pending` in the replicated storage.
    *   Increments a `retry_count` and schedules the next retry using an **exponential backoff** algorithm: $backoff = \min(300, 5 \times 2^{retry\_count})$ seconds.
3.  **Eventual Cleanup:** The lease reaper continuously checks pending leases. Once the database comes back online, the next scheduled retry succeeds, the database role is dropped, and the lease is marked as `revoked`. No credentials are ever silently dropped.

---

## Fresh-VPS Setup Guide

Follow these steps to deploy StrongBox on a clean Linux VPS.

### Prerequisites
Make sure Docker and Docker Compose are installed:
```bash
sudo apt-get update
sudo apt-get install -y docker.io docker-compose-v2
```

### Step 1: Deploy StrongBox
Clone the repository and spin up the services:
```bash
git clone https://github.com/your-username/your-repo-name.git strongbox
cd strongbox
sudo docker compose up -d
```
Verify that all five containers (`strongbox-node1`, `strongbox-node2`, `strongbox-node3`, `strongbox-nginx`, `strongbox-postgres`) are running:
```bash
sudo docker compose ps
```

### Step 2: Initialize the Vault
Call `/v1/sys/init` on Nginx (port 80) to initialize the cluster. This generates the master shares and the root token:
```bash
curl -X POST -H "Content-Type: application/json" \
  -d '{"k": 2, "n": 3}' \
  http://localhost/v1/sys/init
```
**Example Response:**
```json
{
  "shares": [
    "01486d34e9e0...",
    "029a1bcf35e8...",
    "03fd6472bda0..."
  ],
  "root_token": "a1b2c3d4e5f6..."
}
```
> [!IMPORTANT]
> Save the shares and the `root_token` in a secure location. The cluster is currently initialized but **sealed**.

### Step 3: Unseal the Cluster
To unseal the cluster, submit at least $K$ (2) shares to each node individually (ports 8201, 8202, 8203):
```bash
# Unseal Node 1
curl -X POST -d '{"share": "01486d34e9e0..."}' http://localhost:8201/v1/sys/unseal
curl -X POST -d '{"share": "029a1bcf35e8..."}' http://localhost:8201/v1/sys/unseal

# Unseal Node 2
curl -X POST -d '{"share": "01486d34e9e0..."}' http://localhost:8202/v1/sys/unseal
curl -X POST -d '{"share": "029a1bcf35e8..."}' http://localhost:8202/v1/sys/unseal

# Unseal Node 3
curl -X POST -d '{"share": "01486d34e9e0..."}' http://localhost:8203/v1/sys/unseal
curl -X POST -d '{"share": "029a1bcf35e8..."}' http://localhost:8203/v1/sys/unseal
```
Verify unseal status on any node:
```bash
curl http://localhost/v1/sys/health
```

---

## API Examples for Grading Scenarios

Use these curl examples to test the grading scenarios against the live cluster. Replace `ROOT_TOKEN` and `SHARE_X` with your initialized values.

### 1. Init Cluster & Verify Sealed state
Ensure the cluster is sealed on boot:
```bash
# Should return 503 Service Unavailable
curl -i -X PUT -H "Authorization: Bearer ROOT_TOKEN" \
  -d '{"data":"test"}' \
  http://localhost/v1/secrets/app/db
```

### 2. Unseal Nodes & Heap Verification
Unseal the node (submitting shares):
```bash
curl -X POST -d '{"share":"SHARE1"}' http://localhost/v1/sys/unseal
curl -X POST -d '{"share":"SHARE2"}' http://localhost/v1/sys/unseal
```

### 3. Write Secret Versioning
Write a secret and read it back:
```bash
# Write Version 1
curl -X PUT -H "Authorization: Bearer ROOT_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"data": "mysecretpassword"}' \
  http://localhost/v1/secrets/app/db

# Write Version 2
curl -X PUT -H "Authorization: Bearer ROOT_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"data": "newsecretpassword"}' \
  http://localhost/v1/secrets/app/db

# Read latest (Version 2)
curl -H "Authorization: Bearer ROOT_TOKEN" http://localhost/v1/secrets/app/db

# Read Version 1 explicitly
curl -H "Authorization: Bearer ROOT_TOKEN" http://localhost/v1/secrets/app/db?version=1
```

### 4. Policy Check
Create policy and a scoped token:
```bash
# Create policy
curl -X PUT -H "Authorization: Bearer ROOT_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"rules": [{"path": "secret/app/*", "capabilities": ["read"]}]}' \
  http://localhost/v1/policies/app-reader

# Read using token (Succeeds - 200)
curl -i -H "Authorization: Bearer SCOPED_TOKEN" http://localhost/v1/secrets/app/db

# Write using token (Forbidden - 403)
curl -i -X PUT -H "Authorization: Bearer SCOPED_TOKEN" \
  -d '{"data":"hack"}' \
  http://localhost/v1/secrets/app/db

# Read outside policy path (Forbidden - 403)
curl -i -H "Authorization: Bearer SCOPED_TOKEN" http://localhost/v1/secrets/other/x
```

### 5. Token Revocation
Revoke a token and use it:
```bash
# Revoke
curl -X POST -H "Authorization: Bearer ROOT_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"token": "TARGET_TOKEN"}' \
  http://localhost/v1/auth/revoke

# Test revoked token (Unauthorized - 401)
curl -i -H "Authorization: Bearer TARGET_TOKEN" http://localhost/v1/secrets/app/db
```

### 6. Dynamic Postgres Credential
Mint fresh dynamic postgres roles:
```bash
curl -H "Authorization: Bearer ROOT_TOKEN" http://localhost/v1/dynamic-postgres/readonly
```
**Example Response:**
```json
{
  "username": "sb_user_a9f82d",
  "password": "some_password_here",
  "lease": {
    "id": "lease-dynamic-1a2b...",
    "ttl": 300
  }
}
```

### 7. DB-Unreachable & Automatic Recovery
Revoke the lease while target Postgres is offline, then restart Postgres and watch it clean up:
```bash
# 1. Stop Postgres
sudo docker compose stop postgres

# 2. Revoke the lease immediately
curl -X POST -H "Authorization: Bearer ROOT_TOKEN" \
  http://localhost/v1/leases/LEASE_ID/revoke

# 3. Verify status in storage is "revocation_pending"

# 4. Start Postgres
sudo docker compose start postgres

# 5. Wait 10s and verify the role role is successfully dropped from Postgres
```

### 8. Leader Failover Mid-Write
Kill the leader container mid-write and verify state consistency:
```bash
# 1. Stop current leader node (e.g. node1)
sudo docker compose stop strongbox-node1

# 2. Write a secret (Nginx automatically routes to new leader)
curl -X PUT -H "Authorization: Bearer ROOT_TOKEN" \
  -d '{"data": "crashproof"}' \
  http://localhost/v1/secrets/app/failover
```

### 9. Network Partition
Simulate a split network:
```bash
# Stop Node 3 (Node 1 and Node 2 form active majority)
sudo docker compose stop strongbox-node3
# Write succeeds (201)
curl -i -X PUT -H "Authorization: Bearer ROOT_TOKEN" -d '{"data":"ok"}' http://localhost:8201/v1/secrets/app/x

# Stop Node 2 (Node 1 is now in minority partition 1-of-3)
sudo docker compose stop strongbox-node2
# Write is refused with 503 Quorum Lost or connection failure
curl -i -X PUT -H "Authorization: Bearer ROOT_TOKEN" -d '{"data":"fail"}' http://localhost:8201/v1/secrets/app/x
```

### 10. Audit Log Integrity Check
Test audit verification:
```bash
# Run integrity check (exits 0)
sudo docker compose exec node1 bin/strongbox-verify --log /var/log/strongbox/audit.log --secret AUDIT_SECRET

# Modify audit log inside the container manually (corrupting a character)

# Run integrity check again (exits non-zero and names corrupted entry line index)
```
