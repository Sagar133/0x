# 0x

Study and build workspace for gas-optimized DeFi settlement contracts, modeled on the
architecture of [0x Settler](https://github.com/0xProject/0x-settler).

- `src/MiniSettler.sol`: a small, readable settlement contract (see below)
- `test/MiniSettler.fork.t.sol`: end-to-end tests against live Ethereum mainnet (real Permit2,
  real UniswapV3 pools, no mocks)
- `src/math/MulDiv.sol`: full-precision `x * y / d` with explicit rounding (see below)
- `notes/0x-settler-prep-guide.md`: an in-depth breakdown of 0x Settler's architecture, threat
  model and numerical code

## MiniSettler

A swap is a list of **actions** (`IMiniSettlerActions`) that run in order, followed by one
slippage check:

| Action | What it does |
|---|---|
| `TRANSFER_FROM` | Pull the taker's tokens with a single-use Permit2 signature |
| `UNISWAPV3_VIP` | No-custody swap. Permit2 pays the first pool from the taker's wallet *inside the swap callback*, and the last pool pays the recipient directly |
| `UNISWAPV3` | Sell `bps` of the settler's balance along a single or multihop path. This is how splits compose |
| `BASIC` | Generic venue call that writes the sell amount into calldata at `offset` |

### Security design

- **No standing allowances, no TVL.** Users approve Permit2, never the settler. Funds sit in
  the settler only during a transaction.
- **Signatures can't be stolen.** The Permit2 `owner` is always the `execute` caller, held in
  transient storage. A front-runner who copies a signature fails Permit2's signer check.
- **Permit-spending actions are allowed only as the first action.**
- **Callbacks are armed, single-use and pinned to one address.** There is no external callback
  function. Before calling a pool, the settler writes `(expected caller, selector)` to transient
  storage (EIP-1153). `fallback` accepts exactly that call once and clears the slot *before*
  running the handler. Afterwards the settler reverts if the callback never came
  (`CallbackNotSpent`).
- **Pools are derived, not supplied.** Pool addresses come from CREATE2 (factory + init code
  hash), so only genuine UniswapV3 code can be the expected caller.
- **Confused-deputy protection.** `BASIC` refuses to target Permit2 or the settler itself.
- **Slippage is measured on the settler's own balance**, never on the recipient's balance change
  (which a third party could inflate in the same transaction). Per-leg minimums use the
  amount the pool reports.
- **Reentrancy.** The transient `_payer` slot is nonzero for the whole swap and acts as the
  guard.

### Tests

```bash
forge test -vv                      # uses a public RPC at the latest block
MAINNET_RPC_URL=<archive rpc> forge test
```

There are 13 tests:
- happy paths: VIP single hop, VIP multihop, a custody split across two fee tiers
- slippage: final check and per-leg check
- attacks: stolen signature, replayed permit, direct callback call, `BASIC` aimed at Permit2,
  `BASIC` triggering an unarmed pool callback
- input validation, and pool derivation checked against the factory's `getPool`

The attack tests were checked by mutation. With the callback guard deleted, both callback
tests fail. That check caught a broken first version of the direct-callback test: it used a
low-level `.call`, and `expectRevert` does not fail the test in that case.

Measured: VIP USDC→WETH single hop costs about 183k gas for `execute` (warm, fork test).
Deployed size is 5,433 bytes.

### Deliberately left out (compared with 0x Settler)

Native ETH, fees, meta-transactions (Permit2 witness), AllowanceHolder, other venues, the
1-wei leftover trick that avoids a 0→nonzero SSTORE, and hand-written assembly ABI encoding.
Each of these is a natural next step.

### Lesson learned on mainnet

The classic test key `0xA11CE` maps to an address that now has an **EIP-7702 delegation**
on mainnet. Permit2 therefore checked its signatures with ERC-1271 and rejected them. The
fork tests use a fresh key and assert that the taker has no code.

## MulDiv

`MulDiv.mulDiv(x, y, d)` returns floor(x·y/d) and `MulDiv.mulDivUp` returns ceil(x·y/d). Both
are exact for every uint256 input. They revert with `MulDivFailed()` only when `d == 0` or the
rounded result does not fit in 256 bits. `MulDiv.mul512` returns the full 512-bit product.

The algorithm, documented step by step in the source:
1. A 512-bit product from `mul` and `mulmod(x, y, 2^256 - 1)`, using the Chinese Remainder Theorem.
2. Subtract the remainder so the product is an exact multiple of `d`.
3. Factor powers of two out of `d` and fold the high word into the low word.
4. Invert the now-odd `d` mod 2^256 with 6 Newton–Raphson steps. Each step doubles the
   correct bits: 4 → 8 → … → 256.
5. The quotient is the low word times the inverse.

**Rounding rule:** round in the protocol's favor. Use floor for amounts paid out and ceil for
amounts charged, so rounding error can never be turned into profit.

### Verification

No SMT or proof tooling (Halmos, Certora, Lean) is set up yet, so correctness is checked
against **two independent oracles**:

| Test | What it checks | Runs |
|---|---|---|
| `testFuzz_matchesReference` | Exact value *and* revert behavior match a naive reference: 128-bit-limb schoolbook multiply and bit-by-bit long division. The reference shares no tricks with the optimized code | 10,000 |
| `testFuzz_matchesPython` | The same against Python's exact big integers, through Foundry FFI (`test/oracle/muldiv.py`) | 300 |
| `testFuzz_nearOverflowBoundary` | Inputs whose quotient is near 2^256 | 10,000 |
| `testFuzz_floorBrackets` | floor·d ≤ x·y < (floor+1)·d, checked in 512-bit arithmetic | 10,000 |
| `testFuzz_ceilMinusFloor` | ceil − floor = (x·y mod d ≠ 0) | 10,000 |
| `testFuzz_commutative`, `testFuzz_mul512_matchesReference` | Symmetry and the raw 512-bit product | 10,000 each |
| `test_edgeCases` | `d = 0`, a quotient of exactly 2^256, a floor of exactly 2^256−1 with a remainder (so ceil must revert; inputs found by search), and a divisor of 3·2^250 | n/a |

Fuzz inputs are spread across all bit lengths (`_shape`), because uniformly random uint256
values are almost always huge and miss the fast path and small divisors. Any revert other
than `MulDivFailed()`, such as a Panic, fails the test.

**Mutation testing.** Seven deliberate bugs were introduced one at a time, and all seven
were caught:
- dropped borrow in the 512-bit product (in `mul512` and in `mulDiv`)
- `hi ≥ d` overflow check weakened to `hi > d`
- wrong borrow when subtracting the remainder
- only 5 Newton steps
- missing ceil overflow check
- missing `d == 0` check on the fast path

One lesson: random fuzzing **did not** catch the off-by-one in the overflow check. `hi == d`
happens about once in 2^256 random inputs. Only the targeted boundary test and the
hand-picked edge cases caught it.

### Gas

These numbers include the `gasleft()` measurement overhead (`test/math/MulDivGas.t.sol`):

| Path | Gas |
|---|---|
| `mulDiv`, product fits in 256 bits | 223 |
| `mulDiv`, 512-bit product | ~500 |
| `mulDivUp`, 512-bit product | 573 |

### Next steps

- Formal proofs with Halmos (symbolic) or Lean 4 for full-domain guarantees. Fuzzing only
  samples the input space.
- `sqrt`, `log2` and fixed-point `exp`/`ln` with proven error bounds.
