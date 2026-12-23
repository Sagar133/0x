# 0x

Study and build workspace for gas-optimized DeFi settlement contracts, modeled on the
architecture of [0x Settler](https://github.com/0xProject/0x-settler).

- `src/MiniSettler.sol`: a small, readable settlement contract (see below)
- `test/MiniSettler.fork.t.sol`: end-to-end tests against live Ethereum mainnet (real Permit2,
  real UniswapV3 pools, no mocks)
- `src/pq/PQAccount.sol`: a smart account controlled by a post-quantum key, which swaps through
  MiniSettler on X Layer (see [Post-quantum account](#post-quantum-account-x-layer))
- `src/math/MulDiv.sol`: full-precision `x * y / d` with explicit rounding (see below)
- `docs/`: a static web UI for trying MiniSettler on Sepolia, served by GitHub Pages
  (see [Live demo on Sepolia](#live-demo-on-sepolia))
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
- **Known limit: the settler can be made to approve others.** `BASIC` can call a token's
  `approve`, so anyone can leave an allowance *from* the settler. That is worth nothing while
  the settler is empty. It matters only if a swap calls attacker-controlled code while the settler
  holds tokens. The final check still guarantees the taker's minimum of the buy token, but
  not anything above it, or other tokens held at that moment. So set tight minimums and use
  `BASIC` only with venues you trust.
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

There are 20 tests:
- happy paths: VIP single hop, VIP multihop, a custody split across two fee tiers, `BASIC` selling
  through the real Uniswap V2 router (USDC, and BNB, which reverts on `approve(spender, 0)`)
- `BASIC` approval hygiene: no allowance left when the target takes less than approved, a target's
  revert bubbling up unchanged, a USDT-like token (no return value, no nonzero-to-nonzero approve)
- the known limit: `BASIC` can plant an allowance, and what it can take from a later swap stops
  at the taker's minimum
- slippage: final check and per-leg check
- attacks: stolen signature, replayed permit, direct callback call, `BASIC` aimed at Permit2,
  `BASIC` triggering an unarmed pool callback
- input validation, and pool derivation checked against the factory's `getPool`

The attack tests were checked by mutation. With the callback guard deleted, both callback
tests fail. That check caught a broken first version of the direct-callback test: it used a
low-level `.call`, and `expectRevert` does not fail the test in that case.

Measured: VIP USDC→WETH single hop costs about 183k gas for `execute` (warm, fork test).
Deployed size is 5,852 bytes.

### Deliberately left out (compared with 0x Settler)

Native ETH, fees, meta-transactions (Permit2 witness), AllowanceHolder, other venues, the
1-wei leftover trick that avoids a 0→nonzero SSTORE, and hand-written assembly ABI encoding.
Each of these is a natural next step.

### Lesson learned on mainnet

The classic test key `0xA11CE` maps to an address that now has an **EIP-7702 delegation**
on mainnet. Permit2 therefore checked its signatures with ERC-1271 and rejected them. The
fork tests use a fresh key and assert that the taker has no code.

## Post-quantum account (X Layer)

A large enough quantum computer could work out an ECDSA private key from its public key, which
every ordinary wallet reveals with its first transaction. In December 2026
[X Layer](https://www.okx.com/en-us/learn/x-layer-post-quantum-verifiable), OKX's Ethereum L2,
added precompiles that check two NIST-standard post-quantum signatures: ML-DSA-65 and
SLH-DSA-SHA2-128s. This is a small account built on the first one.

- `src/pq/MLDSA65.sol` calls the precompile. A chain without it returns nothing, which counts as
  an invalid signature.
- `src/pq/PQAccount.sol` has no ECDSA owner. `execute` runs a signed batch of calls, and anyone
  can submit it. `isValidSignature` (ERC-1271) lets Permit2 accept the account's signatures.

**MiniSettler did not change.** There are two ways to swap: send the tokens and swap in one signed
batch, or use Permit2 like an ordinary wallet. The first needs one signature instead of two.

Measured on a live X Layer mainnet node, selling 100 USDT0 for WOKB in one pool:

| Taker | Gas | Calldata |
|---|---|---|
| Ordinary wallet, ECDSA through Permit2 | 190,541 | 740 bytes |
| ML-DSA-65 account, one signature | 332,655 | 6,372 bytes |
| ML-DSA-65 account, through Permit2 | 463,155 | 11,812 bytes |

These are `eth_estimateGas` results with state overrides. Nothing was deployed and no transaction
was sent. They are close to, not exactly, like for like: the ordinary wallet had already approved
Permit2, and the last row includes that approval. Most of the extra cost is calldata: a key and
signature take 5,261 bytes, while the precompile's documented price is about 9,000 gas.

```bash
forge test --match-path 'test/pq/*'                 # 11 tests on an X Layer mainnet fork
forge build && python3 script/pq_live_check.py      # the table above
test/oracle/mldsa65_check.sh                        # the test signer against OpenSSL 3.5+
```

Forge does not have the precompile, so the tests forward each check to a real X Layer node.
Six deliberate bugs were each caught by a test: no key check, a nonce that never moves, a digest
that does not name the account, no separate message type, trusting an empty reply, and ignoring
the result. The message-type bug got past the first version of its test, which is why that test
now signs the inner hash of a batch.

**Limits.** Study code, not audited or deployed. No key rotation or recovery, so a lost key means
lost funds. No ERC-4337. The account covers its own authority only: the relayer's transaction, the
tokens' admin keys and the chain itself still rely on other keys. It is a new address, not an
upgrade of an existing wallet.

## Live demo on Sepolia

MiniSettler takes the UniswapV3 factory and pool init code hash as **immutable constructor
arguments**, so the same bytecode runs on mainnet and Sepolia. On Sepolia there is no
dependable liquidity, so the demo brings its own:

- `src/testnet/TestToken.sol`: two ERC-20s, **tUSD** and **tETH**, with a public `faucet()`
- `script/DemoSetup.sol`: creates a tUSD/tETH 0.3% pool on Sepolia's canonical UniswapV3
  factory at 1 tETH = 2,000 tUSD, adds full-range liquidity, and deploys MiniSettler
- `script/DeploySepolia.s.sol`: runs that setup and writes the addresses to
  `docs/deployments/sepolia.json`, which the UI reads
- `test/MiniSettler.sepolia.t.sol`: runs the same setup on a Sepolia fork, then does exactly
  what the UI does (faucet, approve Permit2, sign, swap both ways), and checks that the pool
  matches the factory and that the QuoterV2 quote equals the executed amount

The UI (`docs/index.html`, `docs/app.js`) is plain HTML and ES modules with
[viem](https://viem.sh) from a CDN: no build step. It connects a browser wallet, hands out test
tokens, quotes through QuoterV2, has you sign a Permit2 `PermitTransferFrom`, and sends
`execute(slippage, [UNISWAPV3_VIP(...)])`. It shows the calldata it sent and explains each
step of the settlement.

### Deploy to Sepolia

The deploy script is [`script/DeploySepolia.s.sol`](script/DeploySepolia.s.sol); the setup it
runs is in [`script/DemoSetup.sol`](script/DemoSetup.sol).

1. Copy the example env file and fill it in (`.env` is gitignored):

   ```bash
   cp .env.example .env
   ```

   Set `PRIVATE_KEY` to the key of a **fresh wallet used only for testnets**, funded with a
   little Sepolia ETH from any faucet. `SEPOLIA_RPC_URL` defaults to a public node.

2. Deploy. Foundry loads `.env` automatically, and `sepolia` resolves to `SEPOLIA_RPC_URL`:

   ```bash
   forge script script/DeploySepolia.s.sol --rpc-url sepolia --broadcast
   ```

   Add `--verify` (with `ETHERSCAN_API_KEY` set) to publish the source on Etherscan.

   To keep the key out of a plaintext file instead, leave `PRIVATE_KEY` empty, run
   `cast wallet import deployer --interactive` once, and add `--account deployer`.

3. Commit `docs/deployments/sepolia.json` and push. GitHub Pages serves `docs/` from `main`.

### Try it locally first (no wallet needed)

```bash
anvil --fork-url https://ethereum-sepolia-rpc.publicnode.com
./script/local-demo.sh        # in a second terminal
```

Open <http://localhost:8000/?local>. `?local` talks to anvil and uses its unlocked dev
account, so you can click through faucet → approve → sign & swap without a wallet.

The anvil dev accounts also have EIP-7702 delegations **on Sepolia**, so on a fork Permit2
would check their signatures with ERC-1271 and reject them (the same lesson as below). The
script clears that code on the fork with `anvil_setCode`. If your own wallet is a 7702 smart
account, the UI warns you that Permit2 will go through ERC-1271.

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

### Formal verification (Halmos)

`test/math/MulDiv.halmos.t.sol` has **15 symbolic proofs**, each checked for **every** 256-bit
input. They run in about 55 seconds:

```bash
uv tool install --python 3.12 halmos    # one-time
halmos --match-contract MulDivSymbolicTest --test-parallel
```

Stating the whole spec in one query (x·y/d against a 512-bit reference) times out, because
SMT solvers can't handle 256-bit nonlinear multiplication and division at that size. So the
library is split into small `internal` step functions, which the compiler inlines (gas went
*down*). Each step is proven separately against the library's own code. The algebra that
chains them is short:

| Step | Claim, for all inputs | Proof |
|---|---|---|
| `crtHigh` | From P mod 2^256 and P mod (2^256−1), recovers hi = ⌊P/2^256⌋ for any P ≤ (2^256−1)² | `check_crtHigh` |
| overflow check | ⌊P/d⌋ < 2^256 ⇔ hi < d | algebra: P = hi·2^256 + lo |
| `sub512` | [hi lo] − r with borrow is exact 512-bit subtraction | `check_sub512` |
| `lowestBit` | For d = odd·2^s, returns 2^s | `check_lowestBit` |
| `shiftDown512` | For every s, the low word of [hi lo] >> s (when 2^s divides lo) | `check_shiftDown512_allShifts` |
| `div256` | For every s, (odd·2^s)/2^s = odd | `check_divPow2_allShifts` |
| `newtonSeed` | (3d) xor 2 inverts odd d mod 2^4 | `check_newtonSeed` |
| `newtonStep` | Inverse mod 2^k ⇒ inverse mod 2^2k, for k = 4…128 | `check_newtonStep_*` |
| final multiply | d·inv ≡ 1 ⇒ (q·d mod 2^256)·inv ≡ q | `check_exactDivision` |
| `roundUp` | z+1 when rounding up, revert exactly when that overflows | `check_roundUp` |
| `mulDivUp` | ceil = floor + (remainder ≠ 0), reverts exactly when that overflows | `check_mulDivUp` |

The rest relies on EVM semantics for `mul`, `mulmod` and `div`.

Tricks that made the proofs solvable:
- **Newton's method** in one query (13 chained 256-bit multiplies) times out. Six lemmas of
  the form "correct to k bits ⇒ correct to 2k bits" each solve in under a minute with Yices.
  Z3 timed out on five of the six.
- **Division by a symbolic power of two** times out. With the shift amount fixed it solves
  instantly, so the proof checks all 256 shift amounts, one query each. The `or` is computed
  without branching so the number of paths doesn't multiply.
- **The 512-bit product** reduces to the CRT recombination step, which needs no
  multiplication at all.

**The proofs are mutation-tested too.** Nine deliberate bugs, one per step, were each caught
with a concrete counterexample, every time by the lemma for that step. Two lessons:
- The first `check_mulDivUp` missed a deleted overflow check. It used a checked `f + 1`,
  which panics inside the test, and **Halmos ignores panics other than `assert`**, so the
  bad case was silently skipped.
- The fixed version only *timed out* on the bug, because finding inputs whose floor is
  exactly 2^256−1 is a hard search. Splitting out `roundUp` gave an instant counterexample
  (`z = 2^256−1, up = true`). A timeout is not a catch.

### Testing (Foundry)

The proofs cover every input. The tests below cross-check against independent oracles and
make good regression tests:

| Test | What it checks | Runs |
|---|---|---|
| `testFuzz_matchesReference` | Exact value *and* revert behavior match a naive reference: 128-bit-limb schoolbook multiply and bit-by-bit long division | 10,000 |
| `testFuzz_matchesPython` | The same against Python's exact big integers, through Foundry FFI (`test/oracle/muldiv.py`) | 300 |
| `testFuzz_nearOverflowBoundary` | Inputs whose quotient is near 2^256 | 10,000 |
| `testFuzz_floorBrackets` | floor·d ≤ x·y < (floor+1)·d, checked in 512-bit arithmetic | 10,000 |
| `testFuzz_ceilMinusFloor`, `testFuzz_commutative`, `testFuzz_mul512_matchesReference` | Rounding relation, symmetry, the raw 512-bit product | 10,000 each |
| `test_edgeCases` | `d = 0`, a quotient of exactly 2^256, a floor of exactly 2^256−1 with a remainder (inputs found by search), and a divisor of 3·2^250 | n/a |

Fuzz mutation testing (seven injected bugs) caught all seven. But random fuzzing **missed**
an off-by-one in the overflow check (`hi == d` happens about once in 2^256 random inputs).
Only the boundary test and the hand-picked cases caught it. That is the case for proofs.

### Gas

These numbers include the `gasleft()` measurement overhead (`test/math/MulDivGas.t.sol`):

| Path | Gas |
|---|---|
| `mulDiv`, product fits in 256 bits | 162 |
| `mulDiv`, 512-bit product | ~412 |
| `mulDivUp`, 512-bit product | 484 |

### Next steps

- Prove `mul512` in one query with Bitwuzla, or in Lean 4, to remove the reliance on
  EVM-semantics glue.
- `sqrt`, `log2` and fixed-point `exp`/`ln` with proven error bounds.
