#!/usr/bin/env python3
"""ML-DSA-65 (FIPS 204) key generation and signing for the tests. Standard library only.

Usage: mldsa65.py pk <seed>            prints the 1952-byte public key
       mldsa65.py sign <seed> <msg>    prints publicKey || signature (5261 bytes)
Arguments and output are 0x-prefixed hex. The seed is 32 bytes.

TEST ONLY. It is slow and not constant time, so it leaks the key to anyone who can time it.
Signing is the deterministic variant with an empty context, so the same input always gives the
same output. mldsa65_check.sh compares it byte for byte with OpenSSL.
"""
import sys
from hashlib import shake_128, shake_256

Q, N, D = 8380417, 256, 13
K, L, ETA, TAU, BETA, OMEGA = 6, 5, 4, 49, 196, 55
GAMMA1, GAMMA2, CTILDE = 1 << 19, (Q - 1) // 32, 48


def H(data: bytes, n: int) -> bytes:
    return shake_256(data).digest(n)


ZETAS = [pow(1753, int(format(i, "08b")[::-1], 2), Q) for i in range(N)]


def ntt(a):
    a, m, n = list(a), 0, 128
    while n:
        for s in range(0, N, 2 * n):
            m += 1
            z = ZETAS[m]
            for j in range(s, s + n):
                t = z * a[j + n] % Q
                a[j + n], a[j] = (a[j] - t) % Q, (a[j] + t) % Q
        n >>= 1
    return a


def intt(a):
    a, m, n = list(a), N, 1
    while n < N:
        for s in range(0, N, 2 * n):
            m -= 1
            z = -ZETAS[m]
            for j in range(s, s + n):
                t = a[j]
                a[j], a[j + n] = (t + a[j + n]) % Q, z * (t - a[j + n]) % Q
        n *= 2
    f = pow(N, -1, Q)
    return [x * f % Q for x in a]


def add(a, b):
    return [(x + y) % Q for x, y in zip(a, b)]


def sub(a, b):
    return [(x - y) % Q for x, y in zip(a, b)]


def mul(a, b):
    return [x * y % Q for x, y in zip(a, b)]


def mat_vec(A, v):
    out = []
    for row in A:
        acc = [0] * N
        for a, b in zip(row, v):
            acc = add(acc, mul(a, b))
        out.append(acc)
    return out


def centered(x, m):
    x %= m
    return x - m if x > m // 2 else x


def norm(vec):
    return max(abs(centered(x, Q)) for p in vec for x in p)


def pack(p, bits):
    v = 0
    for i, x in enumerate(p):
        v |= x << (bits * i)
    return v.to_bytes(32 * bits, "little")


def expand_a(rho):
    def poly(r, s):
        buf, out, i = shake_128(rho + bytes([s, r])).digest(1344), [], 0
        while len(out) < N:
            z = buf[i] | buf[i + 1] << 8 | (buf[i + 2] & 0x7F) << 16
            i += 3
            if z < Q:
                out.append(z)
        return out

    return [[poly(r, s) for s in range(L)] for r in range(K)]


def expand_s(rho):
    def poly(n):
        out = []
        for b in H(rho + n.to_bytes(2, "little"), 1024):
            for z in (b & 15, b >> 4):
                if z < 9 and len(out) < N:
                    out.append(ETA - z)
        assert len(out) == N
        return out

    return [poly(i) for i in range(L)], [poly(L + i) for i in range(K)]


def decompose(r):
    r %= Q
    r0 = centered(r, 2 * GAMMA2)
    if r - r0 == Q - 1:
        return 0, r0 - 1
    return (r - r0) // (2 * GAMMA2), r0


def sample_in_ball(seed):
    buf = H(seed, 1024)
    signs, i, c = int.from_bytes(buf[:8], "little"), 8, [0] * N
    for n in range(N - TAU, N):
        while buf[i] > n:
            i += 1
        j = buf[i]
        i += 1
        c[n] = c[j]
        c[j] = -1 if signs & 1 else 1
        signs >>= 1
    return c


def keygen(seed):
    ex = H(seed + bytes([K, L]), 128)
    rho, rho2, key = ex[:32], ex[32:96], ex[96:]
    A = expand_a(rho)
    s1, s2 = expand_s(rho2)
    t = [add(intt(x), e) for x, e in zip(mat_vec(A, [ntt(p) for p in s1]), s2)]
    t0 = [[centered(x, 1 << D) if x % (1 << D) != 1 << (D - 1) else 1 << (D - 1) for x in p] for p in t]
    t1 = [[(x - y) >> D for x, y in zip(p, p0)] for p, p0 in zip(t, t0)]
    pk = rho + b"".join(pack(p, 10) for p in t1)
    return pk, (A, key, H(pk, 64), s1, s2, t0)


def sign(sk, msg):
    A, key, tr, s1, s2, t0 = sk
    s1h, s2h, t0h = ([ntt(p) for p in v] for v in (s1, s2, t0))
    mu = H(tr + b"\x00\x00" + msg, 64)  # 0x00: pure ML-DSA. 0x00: empty context.
    rho2 = H(key + bytes(32) + mu, 64)  # 32 zero bytes: deterministic
    kappa = 0
    while True:
        y = []
        for i in range(L):
            v = int.from_bytes(H(rho2 + (kappa + i).to_bytes(2, "little"), 640), "little")
            y.append([GAMMA1 - (v >> (20 * j) & 0xFFFFF) for j in range(N)])
        kappa += L
        w = [intt(p) for p in mat_vec(A, [ntt(p) for p in y])]
        w1 = [[decompose(x)[0] for x in p] for p in w]
        ctilde = H(mu + b"".join(pack(p, 4) for p in w1), CTILDE)
        ch = ntt(sample_in_ball(ctilde))
        z = [add(p, intt(mul(ch, s))) for p, s in zip(y, s1h)]
        r = [sub(p, intt(mul(ch, s))) for p, s in zip(w, s2h)]
        if norm(z) >= GAMMA1 - BETA or max(abs(decompose(x)[1]) for p in r for x in p) >= GAMMA2 - BETA:
            continue
        ct0 = [intt(mul(ch, p)) for p in t0h]
        hint = [
            [i for i in range(N) if decompose(a[i])[0] != decompose(a[i] + b[i])[0]] for a, b in zip(r, ct0)
        ]
        if norm(ct0) >= GAMMA2 or sum(map(len, hint)) > OMEGA:
            continue
        idx = bytes(i for h in hint for i in h).ljust(OMEGA, b"\x00")
        ends = bytes(sum(map(len, hint[: i + 1])) for i in range(K))
        return ctilde + b"".join(pack([GAMMA1 - centered(x, Q) for x in p], 20) for p in z) + idx + ends


def main():
    seed = bytes.fromhex(sys.argv[2].removeprefix("0x"))
    assert len(seed) == 32
    pk, sk = keygen(seed)
    out = pk if sys.argv[1] == "pk" else pk + sign(sk, bytes.fromhex(sys.argv[3].removeprefix("0x")))
    print("0x" + out.hex())


if __name__ == "__main__":
    main()
