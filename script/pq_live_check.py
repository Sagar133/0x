#!/usr/bin/env python3
"""Runs MiniSettler swaps on a live X Layer mainnet node and prints the gas. Sends no transaction.

It uses eth_call and eth_estimateGas with state overrides: the node pretends the contracts are
deployed and the taker holds USDT0, then runs the swap with its own precompile and pools.

    forge build && python3 script/pq_live_check.py
"""
import hashlib
import json
import os
import subprocess
import sys
import time
import urllib.request

RPC = os.environ.get("XLAYER_RPC_URL", "https://rpc.xlayer.tech")
USDT0, WOKB = "0x779Ded0c9e1022225f8E0630b35a9b54bE713736", "0xe538905cf8410324e03A5A23C1c177a474D59b2b"
FACTORY = "0x4B2ab38DBF28D31D467aA8993f6c2585981D6804"
INIT_HASH = "0xe34f199b19b2b4f47f68442619d555527d244f78a3297ea89325f843f87b8b54"
PERMIT2 = "0x000000000022D473030F116dDEE9F6B43aC78BA3"
SETTLER, ACCOUNT = "0x" + "5e" * 20, "0x" + "ac" * 20
RELAYER, RECIPIENT = "0x" + "be" * 20, "0x" + "ce" * 20
SEED = "0x" + "11" * 32
# The ECDSA taker of the comparison swap. Not a simple key such as 0x2222...: those addresses can
# have EIP-7702 code on mainnet, and then Permit2 checks the signature through ERC-1271.
KEY = "0x" + hashlib.sha256(b"mini-settler live check taker").hexdigest()
SELL = 100 * 10**6
SLIPPAGE = "(address,address,uint256)"
PERMIT = "((address,uint256),uint256,uint256)"


def run(*args):
    return subprocess.run(args, check=True, capture_output=True, text=True).stdout.strip()


def cast(*args):
    return run("cast", *args)


def rpc(method, *params):
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode()
    req = urllib.request.Request(RPC, body, {"Content-Type": "application/json", "User-Agent": "curl/8"})
    with urllib.request.urlopen(req, timeout=20) as r:
        out = json.load(r)
    if "error" in out:
        raise RuntimeError(f"{method}: {out['error']}")
    return out["result"]


def runtime(name, *args):
    """The deployed code of a contract, with its immutables set."""
    code = run("forge", "inspect", name, "bytecode")
    return rpc("eth_call", {"data": code + cast("abi-encode", *args)[2:]}, "latest")


def mapping_slot(key, slot):
    return cast("keccak", cast("abi-encode", "f(bytes32,bytes32)", key, slot))


def word(n):
    return "0x" + format(n, "064x")


def pad(address):
    return "0x" + address[2:].rjust(64, "0")


def find_slot(call, slot_of):
    """The storage slot of a token's balance or allowance, found by trying each."""
    for i in range(110):
        s = slot_of(i)
        if int(rpc("eth_call", {"to": USDT0, "data": call}, "latest", {USDT0: {"stateDiff": {s: word(777)}}}), 16) == 777:
            return s
    raise RuntimeError("storage slot not found")


def balance_slot(who):
    return find_slot(cast("calldata", "balanceOf(address)", who), lambda i: mapping_slot(pad(who), word(i)))


def permit_hash(deadline):
    t = cast("keccak", "TokenPermissions(address token,uint256 amount)")
    p = cast("keccak", "PermitTransferFrom(TokenPermissions permitted,address spender,uint256 nonce,uint256 deadline)TokenPermissions(address token,uint256 amount)")
    inner = cast("keccak", cast("abi-encode", "f(bytes32,address,uint256)", t, USDT0, str(SELL)))
    struct = cast("keccak", cast("abi-encode", "f(bytes32,bytes32,address,uint256,uint256)", p, inner, SETTLER, "0", str(deadline)))
    domain = rpc("eth_call", {"to": PERMIT2, "data": cast("sig", "DOMAIN_SEPARATOR()")}, "latest")
    return cast("keccak", "0x1901" + domain[2:] + struct[2:])


def pq_sign(digest):
    return run("python3", "test/oracle/mldsa65.py", "sign", SEED, digest)


def vip(sig, deadline):
    path = USDT0 + "0001f4" + WOKB[2:]
    action = cast("calldata", f"UNISWAPV3_VIP(address,{PERMIT},bytes,bytes,uint256)", RECIPIENT, f"(({USDT0},{SELL}),0,{deadline})", path, sig, "1")
    zero = "0x" + "0" * 40
    return cast("calldata", f"execute({SLIPPAGE},bytes[])", f"({zero},{zero},0)", f"[{action}]")


def report(name, sender, to, data, state):
    tx = {"from": sender, "to": to, "data": data}
    out = rpc("eth_call", tx, "latest", state)
    gas = int(rpc("eth_estimateGas", tx, "latest", state), 16)
    raw = bytes.fromhex(data[2:])
    print(f"{name:34} ok  gas {gas:>7,}  calldata {len(raw):>6,} bytes")
    return out


def main():
    code = {"code": runtime("MiniSettler", "f(address,bytes32)", FACTORY, INIT_HASH)}
    pk_hash = cast("keccak", run("python3", "test/oracle/mldsa65.py", "pk", SEED))
    account = {"code": runtime("PQAccount", "f(bytes32)", pk_hash)}
    deadline = int(time.time()) + 3600
    print(f"X Layer chain {int(rpc('eth_chainId'), 16)}, block {int(rpc('eth_blockNumber'), 16):,}: sell {SELL / 1e6:.0f} USDT0 for WOKB")

    # 1. An ordinary wallet: ECDSA permit, no custody. Permit2 is approved beforehand.
    taker = cast("wallet", "address", "--private-key", KEY)
    allowance = find_slot(cast("calldata", "allowance(address,address)", taker, PERMIT2), lambda i: mapping_slot(pad(PERMIT2), mapping_slot(pad(taker), word(i))))
    state = {SETTLER: code, USDT0: {"stateDiff": {balance_slot(taker): word(SELL), allowance: word(2**255)}}}
    sig = cast("wallet", "sign", "--no-hash", "--private-key", KEY, permit_hash(deadline))
    report("ECDSA wallet, Permit2", taker, SETTLER, vip(sig, deadline), state)

    # 2 and 3. The account signs with ML-DSA-65 and a relayer sends the transaction.
    funded = {SETTLER: code, ACCOUNT: account, USDT0: {"stateDiff": {balance_slot(ACCOUNT): word(SELL)}}}

    def execute(calls):
        digest = rpc("eth_call", {"to": ACCOUNT, "data": cast("calldata", "executeDigest((address,uint256,bytes)[],uint256,uint256)", calls, "0", str(deadline))}, "latest", funded)
        return cast("calldata", "execute((address,uint256,bytes)[],uint256,bytes)", calls, str(deadline), pq_sign(digest))

    path = USDT0 + "0001f4" + WOKB[2:]
    action = cast("calldata", "UNISWAPV3(address,uint256,bytes,uint256)", SETTLER, "10000", path, "0")
    swap = cast("calldata", f"execute({SLIPPAGE},bytes[])", f"({RECIPIENT},{WOKB},1)", f"[{action}]")
    transfer = cast("calldata", "transfer(address,uint256)", SETTLER, str(SELL))
    one = execute(f"[({USDT0},0,{transfer}),({SETTLER},0,{swap})]")
    report("ML-DSA-65 account, one signature", RELAYER, ACCOUNT, one, funded)

    message = rpc("eth_call", {"to": ACCOUNT, "data": cast("calldata", "messageDigest(bytes32)", permit_hash(deadline))}, "latest", funded)
    approve = cast("calldata", "approve(address,uint256)", PERMIT2, str(SELL))
    two = execute(f"[({USDT0},0,{approve}),({SETTLER},0,{vip(pq_sign(message), deadline)})]")
    report("ML-DSA-65 account, through Permit2", RELAYER, ACCOUNT, two, funded)

    # The same transaction with one bit of the signature flipped must fail.
    raw = bytearray.fromhex(one[2:])
    raw[-200] ^= 1
    try:
        rpc("eth_call", {"from": RELAYER, "to": ACCOUNT, "data": "0x" + raw.hex()}, "latest", funded)
    except RuntimeError as e:
        assert cast("sig", "InvalidSignature()")[2:] in str(e), e
        print("one bit flipped in the signature   rejected with InvalidSignature()")
    else:
        sys.exit("a changed signature was accepted")


if __name__ == "__main__":
    main()
