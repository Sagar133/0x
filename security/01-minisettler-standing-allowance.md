# `BASIC` can leave a standing allowance on the settler

- **Project:** [MiniSettler](https://github.com/Sagar133/0x), my own small settlement contract modelled on 0x Settler. It is unaudited and deployed only on Sepolia.
- **Severity:** Low
- **Status:** path A fixed in `dd00577` (22 December 2026). Path B is a known limit: documented and tested, not blocked.
- **Proof:** [`poc/LeftoverApproval.t.sol`](poc/LeftoverApproval.t.sol), run on a fork of Ethereum mainnet

## Summary

MiniSettler's contract notes said it "holds no standing allowances and no funds between transactions". The allowance half of that was not true. Anyone could use the `BASIC` action to leave an ERC-20 allowance from the settler to an address they control.

I first fixed the obvious path, where a target takes less than it was approved for. While writing this report I found a second path that my fix does not cover.

## Background

`BASIC` lets a swap call a venue the settler has no special code for. It approves the target for the sell amount, then calls it with data the caller supplies. Only Permit2 and the settler itself are refused as targets.

## Path A: the target takes less than it was approved for (fixed)

```solidity
if (address(sellToken) != target) sellToken.forceApprove(target, amount);
(bool ok, bytes memory ret) = target.call(data);
// nothing cleared the approval here
```

An attacker could:

1. Send their own tokens to the settler.
2. Call `BASIC` with a target that takes nothing.
3. Get the tokens back in the final settlement.

The allowance stays. In the test, 1,000,000 USDC goes in and comes back, and an allowance of 1,000,000 USDC remains. The attacker pays only gas.

**Fix:** clear what is left after the call.

```solidity
if (address(sellToken) != target && sellToken.allowance(address(this), target) != 0) {
    sellToken.forceApprove(target, 0);
}
```

The check for a nonzero allowance matters. BNB reverts on `approve(spender, 0)`, so clearing every time would break every full BNB sale. A partial BNB sale still reverts, which I chose over leaving the allowance behind.

## Path B: `BASIC` calls the token directly (known limit)

The target can be the token contract. The attacker sets:

- `sellToken` to a different token, with a sell share of 0
- `target` to WETH
- `data` to `approve(attacker, type(uint256).max)`, plus 32 spare bytes
- `offset` to those spare bytes, so the amount `BASIC` writes changes nothing important

The settler then calls `WETH.approve(attacker, max)` itself. The fix for path A only checks the allowance of `sellToken` to `target`, so it never sees this one. The attacker needs no tokens.

## Impact

The settler is meant to be empty between transactions, so an allowance alone steals nothing. It becomes useful only if attacker code runs in the middle of someone else's swap, while the settler holds their tokens.

I tested that case: a taker sells 1,000 USDC for WETH, which the settler holds. Their next action calls a venue the attacker controls. The minimum output is 1% below the WETH bought.

| | WETH bought | Taker received | Attacker received |
|---|---|---|---|
| No planted allowance | 0.65697 | 0.65697 | 0 |
| Allowance planted first | 0.65697 | 0.65040 | 0.00657 |

The final minimum-output check still holds, so the attacker can take only the gap between the real output and the minimum.

I rate this Low because:

- the taker's swap must include a venue the attacker controls
- the loss of the token being bought is capped by the taker's own minimum
- the settler holds nothing between transactions

A swap that leaves other tokens in the settler, or sets a loose minimum, has more to lose.

## What I did about path B

Blocking the `approve` selector is not enough. Some tokens have other ways to grant spending rights, such as `increaseAllowance`. The options I see are:

1. **Correct the claim.** Document that the settler may have allowances, and that safety comes from holding no funds between transactions and from the final minimum check.
2. **Allow only known venues as `BASIC` targets.** This closes the path, but removes the point of a generic action.

I chose the first. The contract notes, README and website now state the limit, and two tests cover it: one shows the allowance can be left, the other that the taker still gets their minimum. For comparison, the [0x Settler](https://github.com/0xProject/0x-settler) code I read (commit `18f11b3bc`) also does not clear the approval after its own `BASIC` call.

## Reproduce

Copy the test into `test/` in the MiniSettler repo, then run:

```bash
forge test --match-contract LeftoverApprovalPoC --match-test test_poc -vv
```

The first two tests check that no allowance is left, so a failure means the bug is present.

| Test | Before `dd00577` | After `dd00577` |
|---|---|---|
| `test_poc_leftoverAllowance` (path A) | Fails | Passes |
| `test_poc_directApprove` (path B) | Fails | **Fails** |
| `test_poc_impact` (shows the loss) | Passes | Passes |

The WETH amounts move with the live price.

## What I learned

I fixed the example I had in mind instead of the rule I had written down. The useful question was "can any call leave an allowance?", not "does this call clean up after itself?".
