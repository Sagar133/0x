#!/usr/bin/env python3
"""Exact mulDiv oracle using Python's arbitrary-precision integers.

Usage: muldiv.py <x> <y> <d>   (decimal)
Prints ABI-encoded (bool okFloor, uint256 floor, bool okCeil, uint256 ceil) as hex.
"ok" is false when d == 0 or the result does not fit in uint256.
"""
import sys

MAX = 2**256 - 1


def word(v: int) -> str:
    return format(v, "064x")


def main() -> None:
    x, y, d = (int(a) for a in sys.argv[1:4])
    if d == 0:
        floor = ceil = None
    else:
        floor = (x * y) // d
        ceil = -((-(x * y)) // d)
    ok_f = floor is not None and floor <= MAX
    ok_c = ceil is not None and ceil <= MAX
    out = word(int(ok_f)) + word(floor if ok_f else 0) + word(int(ok_c)) + word(ceil if ok_c else 0)
    print("0x" + out)


if __name__ == "__main__":
    main()
