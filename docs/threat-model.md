# Threat Model: StrongBox Secrets Manager

This document provides a security assessment and threat model for **StrongBox**, analyzing assets, threat agents, vulnerabilities, mitigated threats, and non-goals.

---

## 1. Asset Classification

*   **Symmetric Master Key (KEK):** Used to wrap and unwrap per-secret Data Encryption Keys (DEKs). Crucial for decrypting all stored secrets.
*   **Shamir Secret Shares:** Key parts held by operators to reconstruct the KEK on unseal.
*   **Static Secrets (Plaintext):** Stored secret values (credentials, keys).
*   **Database Credentials (Plaintext):** Postgres credentials minted on the fly.
*   **Authentication Tokens:** Server-sideBearer tokens used to authenticate requests.
*   **Audit Logs:** Records of all vault operations. Must be protected against modification and deletion (integrity/tamper evidence).

---

## 2. Threat Profile & Mitigations

### Threat 1: Key Compromise via Heap Dump (Memory Inspection)
*   **Threat:** An attacker obtains a core/heap dump of the running daemon process or the unseal helper.
*   **Countermeasure:**
    *   **Shamir Memory Hygiene:** Submitted shares, reconstructed raw master keys, and intermediate calculation arrays are overwritten with zeros (`0` bytes) in Python before process exit.
    *   **In-Memory XOR Key Splitting:** The KEK is never stored in continuous memory within the long-lived daemon. It is split into two XOR shares (`KEK_A` and `KEK_B`). When performing cryptographic operations, the KEK is briefly reconstructed in a transient local Bash variable and immediately zeroed/unset.

### Threat 2: Plaintext Database Compromise
*   **Threat:** An attacker gains read-only access to the in-memory database file/storage.
*   **Countermeasure:**
    *   **Envelope Encryption:** Every secret is encrypted using its own random Data Encryption Key (DEK). The DEK is encrypted with the master key (KEK) using authenticated **AES-256-GCM** via OpenSSL CMS. Plaintext secrets are never stored at rest or written to disk.

### Threat 3: Replay and Session Hijacking
*   **Threat:** An attacker hijacks an expired or revoked authentication token to access secrets.
*   **Countermeasure:**
    *   **Synchronous Revocation:** Token state is kept in-memory server-side. Revocation deletes the token immediately. There is no cache-TTL or eventual consistency lag; a revoked token fails on the next request.

### Threat 4: Audit Log Tampering
*   **Threat:** An attacker modifies audit logs to cover their tracks.
*   **Countermeasure:**
    *   **HMAC Chaining:** Every log entry contains a cryptographic hash incorporating the previous entry's hash, signed using HMAC-SHA256 with a secret generated on init. Any single-byte modification breaks the chain and is identified by index via the `strongbox-verify` tool.

### Threat 5: Network Partition and Split-Brain Writes
*   **Threat:** A network partition creates a split-brain condition where two leaders accept conflicting writes.
*   **Countermeasure:**
    *   **Quorum Replication:** Writes must be successfully replicated to a majority of cluster nodes (at least 2 out of 3) before being acknowledged to the client. Leaders in a minority partition fail to achieve quorum and refuse writes.

---

## 3. Threat Matrix

| Threat ID | Threat / Attack Vector | Severity | Mitigation Status | Mitigation Details |
| :--- | :--- | :--- | :--- | :--- |
| **STR-1** | Memory dumping of unseal shares | High | **Fully Mitigated** | In-place zeroing of all python ctypes/bytearray buffers before exit. |
| **STR-2** | Memory dumping of long-lived KEK | High | **Mitigated** | KEK stored as XOR shares (`KEK_A ^ KEK_B`). Combined only inside short-lived local variables during cryptographic operations. |
| **STR-3** | Unauthorized access to secrets | Critical | **Fully Mitigated** | Bearer tokens generated from CSPRNG, authenticated using token/path prefix policy check. |
| **STR-4** | Audit trail tampering | Medium | **Fully Mitigated** | Cryptographic HMAC chain with verify CLI checking genesis-to-tip integrity. |
| **STR-5** | Compromised target DB credentials | High | **Fully Mitigated** | Roles minted dynamically with transient leases and automated backend teardown (reaper). |

---

## 4. Non-Goals (Out of Scope)

*   **Root Privilege Host Compromise:** If an attacker gains root privileges on the host VPS running Docker, they can dump the memory of the daemon or read the configurations. Physical host security is the responsibility of the VPS provider.
*   **Timing side-channel analysis:** While we use standard tools, we do not implement constant-time comparison libraries for general API routes.
*   **Operator Misconfiguration:** Leaking Shamir shares or root tokens is outside the control of the vault engine.
