# 0x Settler: Interview Prep Guide

The role is Senior Smart Contract Engineer on 0x Settler. This guide is based on a reading of `github.com/0xProject/0x-settler` at commit `18f11b3b`, the XLayer deployment merge. The repo is cloned locally at `../repos/0x-settler`. File references below are relative to that clone.

---

## 1. What Settler is

Settler is 0x's on-chain settlement contract. Every 0x API swap runs through it. The off-chain 0x router finds a route and encodes it as a list of **actions**. Settler executes those actions atomically and checks slippage at the end.

Four properties set it apart. Be ready to explain each one and why it matters:

| Property | What it means | Why |
|---|---|---|
| **No passive allowances** | Users never `approve(Settler, ∞)`. Tokens come in through a **Permit2 signature** that is used once, or through **AllowanceHolder**, which holds an allowance that lasts only for the current transaction. | Older 0x versions (V4 Exchange Proxy) and other aggregators were drained through arbitrary-call bugs while they held standing approvals. If Settler is compromised, nobody's wallet can be drained. |
| **No TVL** | Settler holds funds only during a transaction. Any leftover dust can be taken by anyone. | Nothing worth stealing sits in the contract. |
| **Immutable** | No proxy and no admin upgrade. A new version is a **new deployment**, registered in an ERC-721-style `Deployer` registry. | Users trust bytecode, not keys. To pause, the registry is repointed. Old instances keep their code but drop out of the registry. |
| **Gas- and size-obsessed** | Heavy Yul, transient storage (EIP-1153), custom ABI decoding, and a size close to the 24 KB EIP-170 limit. | Aggregators compete on price, and gas is part of the price. |

### The four "flavors" (each is a separate contract, identified by an ERC-721 tokenId in the Deployer)

| tokenId | Contract | Entry point | Who submits |
|---|---|---|---|
| 2 | `Settler` (taker-submitted) | `execute(slippage, actions, zid)` / `executeWithPermit` | The user (or via AllowanceHolder) |
| 3 | `SettlerMetaTxn` | `executeMetaTxn(slippage, actions, zid, msgSender, sig)` | A relayer. The user signs a Permit2 **witness** that covers `actions + slippage` |
| 4 | `SettlerIntent` | the same `executeMetaTxn`, restricted to `onlySolver` | Whitelisted solvers. The user signs over **slippage only**, so the solver picks the route |
| 5 | `BridgeSettler` | bridge actions (Across, Relay, Mayan, deBridge, Stargate, LayerZero OFT, CCIP…) | Cross-chain |

Per-chain contracts are in `src/chains/<Chain>/{Common,TakerSubmitted,MetaTxn,Intent,BridgeSettler}.sol`. Each chain mixes in only the venues that exist on it. That keeps every chain's bytecode under 24 KB. There are about 21 chain directories, including Mainnet, Base, Arbitrum, Optimism, Polygon, BNB, Avalanche, Linea, Unichain, Monad, HyperEVM, Plasma, Ink, WorldChain, XLayer, Abstract (zkSync EraVM) and Tempo.

---

## 2. Architecture walkthrough (learn this end to end)

### 2.1 Execution loop: `src/Settler.sol::_execute`

```
execute(slippage, actions[], zid)
  └─ modifier takerSubmitted: TransientStorage.setPayer(msg.sender)   ← reentrancy guard + identity
      ├─ actions[0] → _dispatchVIP  (Permit2-consuming actions: TRANSFER_FROM, UNISWAPV3_VIP, UNISWAPV4_VIP…)
      │                 else _dispatch
      ├─ actions[1..n] → _dispatch only   (VIPs are only allowed first)
      └─ _checkSlippageAndTransfer(slippage)   ← balanceOf(Settler, buyToken) >= minAmountOut, send to recipient
  └─ clearPayer
```

Things to understand here:
- **Actions are `bytes[]`.** Each entry is a 4-byte selector from `ISettlerActions` followed by ABI-encoded args. Settler never actually calls these selectors. It uses them as a dispatch tag.
- **`CalldataDecoder.decodeCall`** (`SettlerBase.sol`) deliberately skips bounds checks. Offsets may be negative or may alias other data. This is safe because the user (or the signer of the witness) controls all of the calldata. It is unsafe in any situation where an attacker controls part of the calldata. Be ready to explain this trade-off.
- **Dispatch is a chain of `super._dispatch` calls** through multiple inheritance (C3 linearization). Each venue mixin claims its own selectors. The comment "Solidity inheritance is stupid" appears often because diamond overrides need explicit `override(A,B)` lists.
- **Final slippage check reads the balance of Settler, not the recipient.** The comment explains why. A `BASIC` call could hit an intent protocol that pays the user directly from somewhere else, so the user's balance increase cannot be trusted. All output for the final check must pass through Settler, even though this costs one extra transfer.
- **`ppm` / BASIS (10,000 bps):** most non-VIP actions sell a *proportion of Settler's current balance*, not an absolute amount. This is how splits and multihops compose: hop 2 sells 100% of what hop 1 produced, without knowing that amount up front.
- **The `amountOut - 1` trick:** `safeTransfer(recipient, amountOut.unsafeDec(amountOut > minAmountOut))` leaves 1 wei in the contract so the next swap doesn't pay the 0→nonzero SSTORE cost (20k gas) for the token balance slot.

### 2.2 Payment layer: `src/core/Permit2Payment.sol` (the most important file)

Settler keeps three **transient storage slots** (EIP-1153 `TSTORE`/`TLOAD`). Each slot is at `keccak("…") - 1` masked to 96 bits, which keeps the slot number small and the code smaller:

| Slot | Contents | Purpose |
|---|---|---|
| `_PAYER_SLOT` | the address whose tokens can be spent (+ bit 160 = "attested") | Acts as `_msgSender()` for the whole swap. A nonzero value is an **implicit reentrancy guard**, so `setPayer` reverts with `ReentrantPayer` |
| `_WITNESS_SLOT` | EIP-712 hash of the signed actions/slippage (metatxn and intent) | Must be **consumed** by the first Permit2 transfer. If it is still set at the end, the call reverts with `WitnessNotSpent`. This proves the signature authorized this exact action list |
| `_OPERATOR_SLOT` | packed `selector(4B) │ internal fn pointer(2B) │ expected caller(20B)` | **The callback mechanism** |

**Callback pattern (`_setOperatorAndCall`):** venues such as UniswapV3 call back into the swapper (`uniswapV3SwapCallback`). Settler has **no external callback functions**. Instead:
1. Before calling the pool, it stores `(pool address, expected selector, internal handler)` in `_OPERATOR_SLOT`.
2. The pool calls Settler. The `fallback` runs `getAndClearCallback()`, which matches `msg.sender` and `msg.sig` against the slot using XOR tricks, clears the slot, and jumps to the stored internal function pointer.
3. After the outer call returns, `checkSpentOperatorAndCallback()` reverts with `CallbackNotSpent` if the callback never fired.

Why this is clever: it saves bytecode (one fallback replaces N external functions), and a callback can only arrive from the single address Settler is calling right now. Settler derives that address from `factory + initHash + tokens + fee` (`_toPool`), so the address is **not attacker-controlled**. A fake pool would have a different CREATE2 address.

**Permit2 integration:** `_transferFrom` hand-encodes `PERMIT2.permitTransferFrom(...)` in assembly to save size. MetaTxn and Intent call `permitWitnessTransferFrom` with the witness type string:
- MetaTxn: `SlippageAndActions(address recipient,address buyToken,uint256 minAmountOut,bytes[] actions)`
- Intent: `Slippage(address recipient,address buyToken,uint256 minAmountOut)`. Because actions are not signed, a solver can pick any route as long as the user gets at least `minAmountOut`. `_mandatorySlippageCheck()` returns true here.

**Percentage-based permits:** if `~permit.amount < BASIS` (the amount is near `type(uint256).max`), the amount is read as "X bps of the user's current balance". This lets wallets offer "sell max" when the exact balance at execution time is unknown.

### 2.3 AllowanceHolder: `src/allowanceholder/AllowanceHolderBase.sol`

This is the alternative to Permit2 for users who already approved the 0x AllowanceHolder (one contract at the same address on every chain):

```
user → AllowanceHolder.exec(operator=Settler, token, amount, target=Settler, data)
         ├─ _rejectIfERC20(target)     ← calls target.balanceOf(x); if it succeeds with 32 bytes, the target might be a token → revert
         ├─ set ephemeral allowance (transient) [operator][owner][token] = amount
         └─ call target with data ++ msg.sender (ERC-2771-style 20-byte suffix)
Settler (during swap) → AllowanceHolder.transferFrom(token, owner, recipient, amt)  ← decrements the ephemeral allowance
```

- **Confused-deputy defense:** AllowanceHolder holds real approvals, so it must never `call` a token with attacker data (for example `transferFrom(victim, attacker)`). `_rejectIfERC20` probes `balanceOf`. Settler deliberately implements `balanceOf` to return 1 byte so it **passes** this check (`AllowanceHolderContext.balanceOf`).
- **Restricted targets:** `_isRestrictedTarget` covers `PERMIT2`, `ALLOWANCE_HOLDER` and Bebop. `BASIC` (an arbitrary call) refuses those targets, because Settler could otherwise be used to spend a Permit2 signature or an AH allowance.
- Permit2 is never used together with AH. When the call is forwarded, `_transferFrom` requires `sig.length == 0` and `nonce == 0`.
- **Formal verification:** `audits/Bailsec AllowanceHolder FV` and `test/fuzz_FV` contain FV of AH. This connects directly to the "Lean 4 / Certora / Halmos" nice-to-have.

### 2.4 Actions catalog (`src/ISettlerActions.sol`, 39 actions)

| Category | Actions | Notes |
|---|---|---|
| Funding | `TRANSFER_FROM`, `METATXN_TRANSFER_FROM`, `NATIVE_CHECK` | Bring the sell token in |
| VIP (no custody) | `UNISWAPV3_VIP`, `UNISWAPV4_VIP`, `BALANCERV3_VIP`, `PANCAKE_INFINITY_VIP`, `EKUBO_VIP`, `MAVERICKV2_VIP`, `METATXN_*_VIP` | Permit2 transfer runs **inside the venue callback** and pays the pool directly. Output goes straight to the user. Must be `actions[0]` |
| AMMs | `UNISWAPV2`, `UNISWAPV3`, `UNISWAPV4`, `VELODROME`, `BALANCERV3`, `EKUBO`, `MAVERICKV2`, `DODOV2`, `CURVE_TRICRYPTO`, `MAKER_PSM`, … | Sell `ppm` of Settler's balance |
| RFQ | `RFQ`, `RFQ_VIP` (disabled) | Maker signs a Permit2 witness of type `Consideration(token, amount, counterparty, partialFillAllowed)` |
| Generic | `BASIC`, `BASIC_PUSH` | Arbitrary call to `pool` with the amount spliced into `data` at `offset`. Escape hatch for any venue |
| Fees / misc | `POSITIVE_SLIPPAGE`, `CHECK_SLIPPAGE` | Surplus capture, intermediate checks |
| Route selection | `SELECT` (`core/Select.sol`) | Try ordered candidate routes through revertable self-calls with a gas cap and take the first one that succeeds. This is new and was audited by Bailsec, Dedaub and Halborn in 2026 |
| Attestation | `ATTEST` (`core/Attest.sol`) | EIP-712-signed `(taker, zid, deadline)`. Venues can query `attestation()` during the swap, for example to whitelist flow |

### 2.5 Flash-accounting venues: UniswapV4, BalancerV3, Ekubo, PancakeInfinity

`src/core/FlashAccountingCommon.sol` (911 lines). These venues use **unlock → callback → settle deltas** (the singleton PoolManager pattern). Settler has to track per-token credit and debt across multi-hop fills. It does this with an **in-memory perfect-hash table**:
- `hash = mulmod(token, hashMul, hashMod) % MAX_TOKENS`. The **off-chain solver searches for `hashMul`/`hashMod`** that give no collisions for the tokens in this route. A collision reverts with `TokenHashCollision`.
- The result is an O(1) token→Note lookup with no on-chain collision handling. This is the "advanced onchain data structures" theme from the JD. Expect questions on it.

### 2.6 Numerical code: `src/utils/512Math.sol` (2,027 lines)

This is a full 512-bit unsigned integer library: add, sub, mul, `mulmod`-based full-width multiply, and 512/512 division using Remco Bloemen–style modular inverses (`_twos`, `_toOdd256`, Newton iteration). The JD calls out "numerical algorithms … fixed-point math, rounding, precision loss", and this file is where that lives. It is used for `ppm × balance` without overflow (`tmp().omul(balance, ppm).unsafeDiv(BASIS)`) and for exact-output math in some venues.

Things you should be able to do on a whiteboard:
- `mulDiv(a, b, d)` with a 512-bit intermediate (Remco's algorithm): the `mul` + `mulmod` trick to get the high word, factoring out powers of two, the modular inverse by Newton–Raphson (each iteration doubles the correct bits: 8→16→…→256)
- When to round up and when to round down (always **against the user / in favor of the protocol**), and how to prove that rounding cannot be chained into a profit
- Q64.96 `sqrtPriceX96` in UniswapV3, tick math, why `sqrtPriceLimitX96` is part of the encoded path

### 2.7 Deployment: `src/deployer/Deployer.sol` + `SafeGuard.sol`

- `Deployer` is a UUPS-upgradeable **ERC-721-ish registry**. `ownerOf(tokenId)` returns the **current Settler address** for that flavor. Integrators look up the current address on-chain instead of hard-coding it.
- `deploy(feature, initCode)` uses **CREATE3** (`utils/Create3.sol`), so addresses are deterministic and do not depend on bytecode. Each deploy pushes onto a linked list of nonces, which gives `prev`/`next` instances.
- `remove` / `removeAll` act as the **pause switch**: the instance is pulled from the registry and `ownerOf` stops pointing at it. The Settler constructor asserts `DEPLOYER.ownerOf(_tokenId()) == address(this)`, and emits `GitCommit(bytes20)` so every deployment links to source.
- `SafeGuard.sol` (1,299 lines) is a Safe{Wallet} **guard that enforces a timelock** on the multisig that controls the Deployer. Audited by Bailsec and Dedaub.
- 0x API "dwell time": after a new deploy the API keeps serving the old instance for a while, so in-flight quotes stay valid.

---

## 3. Threat model (be fluent in this)

Organize answers around **who is untrusted** and **what could go wrong**:

1. **Arbitrary-call abuse (BASIC).** The attacker uses `BASIC` to make Settler call `PERMIT2.permitTransferFrom` with someone else's signature, or `AllowanceHolder.transferFrom`. Defense: `_isRestrictedTarget`. Bebop is also restricted because it does `transferFrom(msg.sender)`.
2. **Confused deputy in AllowanceHolder.** Defense: the `_rejectIfERC20` probe, plus `msg.sender == address(this)` handling for forwarded calls.
3. **Fake callbacks.** An attacker contract calls Settler's fallback pretending to be a pool. Defense: `_OPERATOR_SLOT` stores the exact expected caller, which comes from CREATE2 derivation with a trusted init hash. This is why the venue-integration checklist in `AGENTS.md` requires recompiling to deployed bytecode, checking init hashes, and confirming there is no admin control.
4. **Callback data tampering.** In the UniV3 callback, `data` carries the permit and signature and skips bounds checks. This is only safe because a genuine pool returns `data` unmodified. A fork that modifies `data` could make Settler pay the wrong token.
5. **Permit / witness replay or substitution.** MetaTxn: the witness binds the actions, and `WitnessNotSpent` forces it to be consumed. Intent: the witness binds slippage only, and solvers are whitelisted (`onlySolver`, a Safe-style circular linked list in storage).
6. **Reentrancy.** The transient payer slot is the guard. Callbacks are single-shot because the operator slot is cleared *before* the handler runs.
7. **Slippage measurement spoofing.** Settler measures only its own balance, never the recipient's balance change. A per-leg `minBuyAmount` uses the venue's reported output.
8. **Fee-on-transfer / weird ERC20s.** `UNISWAPV4(feeOnTransfer)`, `safeApproveIfBelow`, USDT-style approve, missing return values (`SafeTransferLib`), tokens with no code: "a call to an address with no code is a failure".
9. **Dirty bits.** The policy is to revert on dirty bits in calldata or returndata and silently clean them on the stack. Watch for `shl(0x60, …)` and `shr(0x60, shl(0x60, …))` everywhere.
10. **Chain-specific EVM differences.** zkSync EraVM uses different CREATE2 derivation (`deriveDeterministicContractEraVm`). Some chains lack PUSH0 or transient storage (hence `AllowanceHolderOld` / `TransientStorageMock`). The project targets EVM `osaka`.

---

## 4. Their engineering culture (read `AGENTS.md` / `CLAUDE.md` in the repo)

What they value. Mirror this in your interview answers:
- "Much of this codebase is deliberate." Read `git log -p` and `git blame` before you call something a bug.
- **Smallest diff.** Contracts sit right at 24 KB.
- **Justify every check** from the threat model. Leave out checks that only protect users from their own mistakes.
- **Measure gas *and* bytecode.** When gas is equal, prefer the smaller bytecode.
- **Assembly style:** hex literals, the literal on the left (`add(0x40, ptr)`), revert with a `uint32` selector at `0x1c`, combine conditions with `FastLogic` instead of branching.
- **Fork tests against live pools, no mocks** of the contract under test or of infrastructure (Permit2, PoolManager).
- "Working is not the same as correct": ask what an attacker could do with it.
- They are building **AI tooling** for writing and verifying contracts. The repo already has `AGENTS.md`. Talk about how you'd use LLM agents safely, for example to generate fork tests and invariants, with humans reviewing every line.

---

## 5. Likely interview questions (practice out loud)

**Design / architecture**
1. Why Permit2 SignatureTransfer instead of AllowanceTransfer? (Single use, no standing allowance, and the witness binds intent. The cost is a second signature prompt.)
2. Walk through a UniswapV3_VIP trade from signature to tokens in wallet. How many token transfers happen? (Two: pool→user and user→pool, with zero custody.)
3. Why does the final slippage check use Settler's balance and not the recipient's?
4. Design adding a new CLMM fork. What do you verify? (Go through the six-point checklist in AGENTS.md.)
5. How would you add a venue whose callback has a selector that collides with an existing one?
6. MetaTxn vs Intent: what does each sign, and what can the relayer or solver still do?
7. How does Settler pause without an admin key in the contract?
8. Why CREATE3 rather than CREATE2 for Settler deployments?
9. What does `SELECT` do, and why must the trial calls be gas-capped and revert-tolerant? (Think about the 63/64 rule and griefing.)

**Security**
10. Find the bug: a `BASIC` action targeting Permit2. Then targeting AllowanceHolder. Then targeting a token's `transferFrom`.
11. What if a UniswapV3 fork's factory is upgradeable? What if the pools are upgradeable?
12. Explain the transient-storage reentrancy guard. What breaks if a callback is never spent? (`CallbackNotSpent`.)
13. A token blacklists Settler mid-route. What happens?
14. How do you test against real chain state? (`forge test --fork-url … --fork-block-number`, `cast call`, `cast run <tx>` traces.)

**Gas / low level**
15. Why are transient slots `keccak - 1` masked to 96 bits? (Smaller PUSH, smaller code.)
16. Why leave 1 wei of buy token in the contract?
17. Write `mulDiv` in Yul with full 512-bit precision and explain the rounding.
18. When would you choose the smaller-bytecode version over the cheaper-gas version?
19. Hand-encode a call to `permitTransferFrom` in assembly. Where does the free memory pointer go?
20. What changed with EIP-1153, EIP-7702 (EOAs with code, which breaks `extcodesize == 0` assumptions), PUSH0, MCOPY, Osaka/Fusaka? What's the post-quantum concern? (ECDSA permits/signatures, so think about account abstraction and alternative signature schemes.)

**Numerical / data structures**
21. Perfect hashing for the flash-accounting token table: how would you search for `hashMul`/`hashMod` off-chain, and what's the expected number of tries?
22. Precision loss in `ppm` splits across N legs. Can dust accumulate or be stolen?
23. Implement sqrt / log2 / exp fixed-point on-chain, with error bounds.

---

## 6. Hands-on plan (the "let's start building" part)

### Week 1: run the codebase
```bash
cd repos/0x-settler
git submodule update --init --recursive
forge build                      # via-IR, slow first time
forge test --match-path 'test/unit/*'
export MAINNET_RPC_URL=...       # Alchemy/Infura/free RPC
FOUNDRY_PROFILE=integration forge test --match-contract UniswapV3 -vvv
```
- Trace one real Settler mainnet transaction: `cast run <txhash> --rpc-url $MAINNET_RPC_URL`. Map every call back to the code paths above.
- Read three audit PDFs in `audits/`: OpenZeppelin 2024, the SELECT reports and the Bailsec AllowanceHolder FV. Note each finding and its fix.

### Weeks 2–3: build portfolio pieces that line up with the JD
Pick 2–3. Each should end up as a public GitHub repo with a README, tests, gas snapshots and a threat model:

1. **Mini-Settler**: Permit2 + action dispatch + transient-storage callback guard + UniswapV3/V4 VIP, fork-tested on mainnet. This shows you understand their architecture from first principles.
2. **512-bit `mulDiv` / fixed-point library** with Halmos or Lean 4 proofs of rounding direction and no-overflow. This covers the numerical-methods requirement *and* the FV nice-to-have.
3. **Formally verified ephemeral-allowance contract** (an AllowanceHolder clone) in Certora or Halmos. The invariant is that allowances never outlive the tx and only the operator can spend them.
4. **A real contribution to 0x-settler**: a documented gas optimization with before/after `forge snapshot`, or a new fork test. Even a well-argued issue counts. Follow their `CONTRIBUTING.md`.

### Week 4: application package
- Resume bullets should lead with **mainnet systems you designed** (they explicitly say "more than ERC-20s or Uniswap forks").
- A short cover note that references specific Settler internals (the callback/operator slot, witness spending, SELECT) and what you would build next.

---

## 7. Key files cheat sheet

| File | Read for |
|---|---|
| `AGENTS.md` | Their engineering rules. Read twice |
| `src/Settler.sol` | Taker entrypoint, VIP dispatch, the `_execute` loop |
| `src/SettlerBase.sol` | `CalldataDecoder`, slippage check, base actions |
| `src/core/Permit2Payment.sol` | Transient storage, callbacks, Permit2 encoding, taker/metatxn/intent payment |
| `src/allowanceholder/AllowanceHolderBase.sol` | Ephemeral allowances, confused-deputy check |
| `src/SettlerMetaTxn.sol`, `src/SettlerIntent.sol` | Witness flows, solver list |
| `src/core/UniswapV3Fork.sol` | Path encoding, CREATE2 pool derivation, callback payment |
| `src/core/FlashAccountingCommon.sol` | Perfect-hash Note table for V4/Balancer/Ekubo |
| `src/core/Select.sol` | Revertable candidate-route selection |
| `src/utils/512Math.sol` | Numerical core |
| `src/deployer/Deployer.sol`, `SafeGuard.sol` | Registry, CREATE3, pause, timelocked Safe |
| `UNISWAPV3_FORKS.md` | Every supported fork, with upgradeability notes |
| `audits/` | 16 reports |
