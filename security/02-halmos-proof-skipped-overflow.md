# A symbolic proof passed on code with its overflow check deleted

- **Project:** the `MulDiv` library in [my 0x repo](https://github.com/Sagar133/0x)
- **Type:** gap in a proof. The library itself was correct.
- **Status:** fixed
- **Tools:** Halmos 0.3.3, Foundry

## Summary

I wrote a Halmos proof that `mulDivUp` rounds up correctly and reverts when the result does not fit in 256 bits. To test the proof, I deleted the overflow check from the library. The proof still passed.

The test's own arithmetic overflowed in exactly the case that mattered. By default, Halmos counts only `assert` failures (panic code `0x01`), so it did not report that path.

## The code

`mulDivUp` adds 1 to the rounded-down result when there is a remainder. If that result is already the largest `uint256`, it must revert:

```solidity
if (z == type(uint256).max) _fail(); // the line I deleted
unchecked { ++z; }
```

Without that line, the result wraps to 0. In a protocol that uses this to work out what a user owes, the charge would be zero.

## Why the proof missed it

The first version of the check did this, where `f` is the rounded-down result and `c` is the rounded-up one:

```solidity
assert(c == (mulmod(x, y, d) == 0 ? f : f + 1));
```

When `f` is the largest `uint256`, `f + 1` overflows inside the test. Solidity reverts with panic `0x11` before `assert` runs. Halmos treats that as an ordinary revert, so the one failing case disappears and the result is a pass.

This is documented Halmos behaviour, not a bug in Halmos. The mistake was mine.

## The fix

**1. Check the edge case directly, and avoid checked arithmetic in the test.**

```solidity
assert(f != type(uint256).max);
unchecked { assert(c == f + 1); }
```

**2. Move the rounding step into its own function and prove it alone.** With the first fix only, the solver timed out on the broken library, because it has to find three numbers whose result is exactly 2^256 − 1. A timeout does not tell you there is a bug. The separate `check_roundUp` has no multiplication, so it answers at once.

## Results on the broken library

| Check | Result | Time |
|---|---|---|
| Original style `check_mulDivUp` | **Passes (wrong)** | 0.13 s |
| Fixed `check_mulDivUp` | Times out | 60 s limit |
| `check_roundUp` | Fails: `z = 2^256 − 1, up = true` | 0.12 s |
| Original style, rounding step only | **Passes (wrong)** | 0.02 s |
| The same, with `--panic-error-codes '*'` | Fails with the same counterexample | 0.13 s |

The original version was never committed, so I rebuilt it from my notes for this table.

Ordinary fuzzing had the same blind spot. On the broken library, 10,000 runs of the main fuzz test passed. Only a test aimed at the boundary and a hand-picked case caught it.

## Reproduce

1. In `src/math/MulDiv.sol`, delete the `if (z == type(uint256).max) _fail();` line from `roundUp`.
2. Add this to `test/math/MulDiv.halmos.t.sol`:

```solidity
function check_old_roundUp(uint256 z, bool up) public view {
    try h.roundUp(z, up) returns (uint256 c) {
        assert(c == (up ? z + 1 : z));
    } catch {
        assert(up && z == type(uint256).max);
    }
}
```

3. Run each of these. The first passes and the other two fail:

```bash
halmos --match-contract MulDivSymbolicTest --function check_old_roundUp
halmos --match-contract MulDivSymbolicTest --function check_old_roundUp --panic-error-codes '*'
halmos --match-contract MulDivSymbolicTest --function check_roundUp
```

## What I check now

- Break the code on purpose and confirm the proof fails. A passing proof alone says little.
- Do not use checked arithmetic on values the test is trying to push to the limit.
- Treat a timeout as "unknown", never as a pass.
- Consider `--panic-error-codes '*'`, so that no panic is skipped without a warning.
