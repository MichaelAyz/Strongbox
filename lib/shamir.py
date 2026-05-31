#!/usr/bin/env python3
import sys
import os

# Galois Field arithmetic in GF(2^8)
# Prime polynomial: x^8 + x^4 + x^3 + x + 1 (0x11B)
def gf_mul(a, b):
    p = 0
    for _ in range(8):
        if b & 1:
            p ^= a
        hi_bit_set = a & 0x80
        a = (a << 1) & 0xFF
        if hi_bit_set:
            a ^= 0x1B
        b >>= 1
    return p

def gf_inv(a):
    if a == 0:
        raise ZeroDivisionError("Zero has no multiplicative inverse")
    for i in range(1, 256):
        if gf_mul(a, i) == 1:
            return i
    raise ValueError("No inverse found")

def eval_poly(coefs, x):
    result = 0
    for c in reversed(coefs):
        result = gf_mul(result, x) ^ c
    return result

def interpolate_at_zero(points):
    result = 0
    for i in range(len(points)):
        xi, yi = points[i]
        num = 1
        den = 1
        for j in range(len(points)):
            if j == i:
                continue
            xj, _ = points[j]
            num = gf_mul(num, xj)
            den = gf_mul(den, xj ^ xi)
        term = gf_mul(yi, gf_mul(num, gf_inv(den)))
        result ^= term
    return result

def zero_buffer(buf):
    if isinstance(buf, bytearray):
        for i in range(len(buf)):
            buf[i] = 0
    elif isinstance(buf, list):
        for item in buf:
            zero_buffer(item)

def cmd_split(k, n):
    # Read secret (32 bytes hex) from stdin
    secret_hex = sys.stdin.read().strip()
    secret = bytearray.fromhex(secret_hex)
    if len(secret) != 32:
        raise ValueError("Secret must be exactly 32 bytes (64 hex characters)")

    shares = [bytearray([x]) for x in range(1, n + 1)]
    coefs_list = []
    try:
        for byte in secret:
            coefs = bytearray([byte] + [os.urandom(1)[0] for _ in range(k - 1)])
            coefs_list.append(coefs)
            for x in range(1, n + 1):
                y = eval_poly(coefs, x)
                shares[x-1].append(y)
        
        for s in shares:
            print(s.hex())
    finally:
        # Zero all buffers
        zero_buffer(secret)
        zero_buffer(shares)
        zero_buffer(coefs_list)

def cmd_reconstruct():
    # Read shares from stdin
    shares_hex = sys.stdin.read().strip().split()
    shares = [bytearray.fromhex(s) for s in shares_hex]
    if not shares:
        raise ValueError("No shares provided")
    
    secret_len = len(shares[0]) - 1
    secret = bytearray(secret_len)
    try:
        for byte_idx in range(secret_len):
            points = []
            for share in shares:
                x = share[0]
                y = share[1 + byte_idx]
                points.append((x, y))
            secret[byte_idx] = interpolate_at_zero(points)
        print(secret.hex())
    finally:
        zero_buffer(secret)
        zero_buffer(shares)

def main():
    if len(sys.argv) < 2:
        print("Usage: shamir.py [split <K> <N> | reconstruct]", file=sys.stderr)
        sys.exit(1)
    
    cmd = sys.argv[1]
    if cmd == "split":
        if len(sys.argv) < 4:
            print("Usage: shamir.py split <K> <N>", file=sys.stderr)
            sys.exit(1)
        k = int(sys.argv[2])
        n = int(sys.argv[3])
        cmd_split(k, n)
    elif cmd == "reconstruct":
        cmd_reconstruct()
    else:
        print(f"Unknown command: {cmd}", file=sys.stderr)
        sys.exit(1)

if __name__ == "__main__":
    main()
