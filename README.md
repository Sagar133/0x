# 0x

Study and build workspace for gas-optimized DeFi settlement contracts, modeled on the
architecture of [0x Settler](https://github.com/0xProject/0x-settler).

- `src/MiniSettler.sol`: a small, readable settlement contract (see below)
- `test/MiniSettler.fork.t.sol`: end-to-end tests against live Ethereum mainnet (real Permit2,
  real UniswapV3 pools, no mocks)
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
