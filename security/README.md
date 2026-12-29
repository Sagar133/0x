# Security findings

Bugs I found, how they could be used, a test that proves each one, and what fixed them.

| # | Finding | Where | Severity | Status |
|---|---|---|---|---|
| 1 | [`BASIC` can leave a standing allowance on the settler](01-minisettler-standing-allowance.md) | MiniSettler (my own code) | Low | One path fixed, one documented as a known limit |
| 2 | [A symbolic proof passed on code with its overflow check deleted](02-halmos-proof-skipped-overflow.md) | MulDiv proofs (my own code) | Test gap, no contract bug | Fixed |

Both are in my own code, which is unaudited and runs only on a testnet.
