# Task: implement `MorphoLeverageStrategy` — single-transaction leveraged staking

Implement a new strategy for this repo that lets a user open a leveraged wstETH position against
Morpho Blue in a single transaction, at any target leverage, without iterative looping.

Read `CLAUDE.md` first (it loads automatically). Background research, optional but useful:
`docs/strategy-proposals/01-morpho-leverage.md`.

There is an existing WIP at `src/strategy/AaveLeverageStrategy.sol`. **Read its contract-level `@dev`
notes 0–4 before starting** — the design reasoning there is good and carries over almost entirely.
This task replaces the Aave backend with Morpho, not the design.

## Mechanism

**Build (one transaction).** Deposit ETH → stv to the user's forwarder; mint wstETH; supply as Morpho
collateral. Call `morpho.supplyCollateral(marketParams, extra, onBehalf = forwarder, data)` with
non-empty `data`, which triggers `onMorphoSupplyCollateral`. Inside the callback: borrow WETH against
the just-credited position, unwrap to ETH, `depositETH` + `mintWsteth` again, and hand the resulting
wstETH over as the collateral that was promised.

**Unwind.** Flash-borrow WETH (fee-free on Morpho) → `repay` the forwarder's debt →
`withdrawCollateral` → swap part of the wstETH back to WETH via the existing
`src/interfaces/ISwapAdapter.sol` → close the loan. Leftover wstETH stays at the forwarder for
`burnWsteth` / `requestWithdrawalFromPool`.

**Build mints natively; only unwind swaps.** This is deliberate — see `AaveLeverageStrategy` note #0.
Buying wstETH on a DEX during the build leg would source it from existing supply, contributing nothing
to the node operator's stake and paying avoidable fees. Unwinding cannot use the same trick because
converting wstETH back to ETH requires Lido's asynchronous withdrawal queue, which cannot complete in
one transaction. **Do not "simplify" the build leg into a swap.**

## Verified Morpho facts — checked against `morpho-blue/src/Morpho.sol`, build on these

1. `onMorphoSupplyCollateral` fires **before** the collateral `safeTransferFrom`. Borrowing against
   just-credited collateral inside the callback and using the proceeds to fund the transfer is the
   intended pattern.
2. The callback is invoked on `msg.sender` — see the custody caveat below.
3. `borrow` with `onBehalf != msg.sender` requires `_isSenderAuthorized(onBehalf)`, i.e. one
   `setAuthorization` call. **`repay` requires no authorization at all**, so the unwind leg needs no
   approval. (Same asymmetry Aave has; see `AaveLeverageStrategy` note #3.)
4. `flashLoan` charges **no fee**.

**Custody caveat (from fact 2).** Because Morpho invokes the callback on `msg.sender` and pulls
collateral from `msg.sender`, the **strategy** must be the caller — so wstETH transits the strategy
contract mid-transaction rather than staying in the user's forwarder, even though the Morpho position
is credited to `onBehalf = forwarder`. This is a real, transient deviation from the codebase's
"custody never leaves the forwarder" invariant, and it is the same deviation `AaveLeverageStrategy`
already makes by being the flash-loan receiver. **Document it in the contract header, and assert that
no wstETH or WETH is left on the strategy at the end of any state-changing call.**

## Decisions already made — do not re-litigate

- `DECIDED:` **Morpho, not Aave.** Immutable isolated markets (a Morpho market is a fixed
  `(loan, collateral, oracle, irm, lltv)` tuple that governance cannot change) beat Aave e-mode
  parameters that Aave governance can change under a deployed strategy. Plus fee-free flash loans and
  a single `setAuthorization` instead of per-debt-token credit delegation.
- `DECIDED:` **One immutable market per deployment.** Store the `MarketParams` components as
  immutables and rebuild the struct in memory (a struct cannot be `immutable`). No admin-settable
  market; if a better market launches, redeploy.
- `DECIDED:` **No on-chain price oracle.** Follow `AaveLeverageStrategy` note #1. All sizing is
  caller-supplied. For the post-condition, **use caller-supplied `minCollateralAfter` /
  `maxDebtAfter` raw-amount assertions rather than deriving a health factor from the market's
  oracle.** This keeps the contract fully oracle-free. Expose a separate `healthFactorOf()` view that
  *does* read the market oracle, clearly marked as UI-only and non-authoritative.
- `DECIDED:` **Ship in two milestones.** Milestone 1 is supply-only Morpho (no leverage) and is
  independently shippable. Milestone 2 adds the callback legs. Do not start milestone 2 until
  milestone 1 is green.
- `DECIDED:` **Leverage gets its own pausable feature** (`LEVERAGE_FEATURE`), separate from
  `SUPPLY_FEATURE`, so leverage can be killed in a crisis without freezing plain supply or exits.

## Repo conventions you must follow

- Solidity 0.8.30, Foundry. Run `forge fmt` before finishing — CI runs `forge fmt --check`.
- Unit tests: `FOUNDRY_PROFILE=test forge test --match-path 'test/unit/morpho/*' -vvv`
- `SCREAMING_CASE` immutables/constants are intentional (`foundry.toml [profile.lint]` disables the
  mixed-case lints). Do not "fix" them.
- On Windows, run everything under WSL2.
- `src/strategy/AaveStrategy.sol` is the fully-commented reference for the non-leverage parts. Match
  its habit of documenting design decisions inline.

## Architectural constraints — these cause real bugs if missed

1. Deployed behind `OssifiableProxy` by `Factory.createPoolFinish`, which calls
   `initialize(admin, pauser)`. Constructor must call `_disableInitializers()`.
2. **Use ERC-7201 namespaced storage** — follow `src/strategy/AaveLeverageStrategy.sol:139`.
   `AaveStrategy.sol:75-76` uses plain slots behind a proxy; that is a latent upgrade hazard, **do not
   copy it**.
3. **The strategy ships PAUSED.** Constructor calls `_pauseFeature(SUPPLY_FEATURE)`, and `Factory`
   grants only `DEFAULT_ADMIN_ROLE` and `SUPPLY_PAUSE_ROLE` — **`SUPPLY_RESUME_ROLE` is never granted
   by anything in `src/`.** Document in the deploy script that the timelock must grant it and call
   `resumeSupply()`.
4. `StrategyCallForwarder` has **no callback hooks** — it cannot be the Morpho callback receiver.
   That is why the strategy itself is the receiver (fact 2 above).
5. Leverage is capped by the **pool**, not by Morpho's LTV. `calcStethSharesToMintForAssets` is
   `mulDiv(assets, BP - reserveRatioBP, BP)` (`StvStETHPool.sol:396`) — strictly linear — so recursive
   minting sums to `E / reserveRatio` and **max native leverage = 1/reserveRatio**. Derive any
   advertised max from pool config, never from Morpho's LLTV. Always respect
   `remainingMintingCapacitySharesOf`.
6. Only the strategy proxy is allowlisted on the pool (`Factory.sol:629`); `_checkAllowList` guards
   only `_deposit` (`AllowList.sol:86`), so forwarders calling `mintWsteth` work unallowlisted.
7. Watch the 24KB limit — this will be the largest strategy in the repo. **Check size after milestone
   1, not at the end.**

## Scope — build this

**Interfaces** — `src/interfaces/morpho/`:
- `IMorpho.sol` — `supplyCollateral`, `withdrawCollateral`, `borrow`, `repay`, `flashLoan`,
  `setAuthorization`, `position`, `market`, plus `MarketParams` / `Id`.

  > **Shared file.** `task-02-lending-router.md` also creates `src/interfaces/morpho/IMorpho.sol`
  > (it needs `supply` / `withdraw` for its venue adapter). If the file already exists, **extend it —
  > do not overwrite it**, and keep both task's methods. Same for any `MockMorpho` in `test/mocks/`:
  > extend rather than replace. These are the only two files the two tasks share.
- `IMorphoSupplyCollateralCallback.sol`, `IMorphoRepayCallback.sol`, `IMorphoFlashLoanCallback.sol`.
- `IMorphoOracle.sol` — for the UI-only `healthFactorOf` view.

**Contracts:**
- `src/strategy/MorphoLeverageStrategy.sol` — implements `IStrategy` + the Morpho callback
  interfaces; inherits `AllowList`, `FeaturePausable`, `StrategyCallForwarderRegistry`.
  Immutables: `POOL`, `WSTETH`, `MORPHO`, `WETH`, `SWAP_ADAPTER`, and the `MarketParams` components.
- `src/factories/MorphoLeverageStrategyFactory.sol` — mirror `src/factories/AaveStrategyFactory.sol`.
  `STRATEGY_ID = keccak256("strategy.morpho-leverage.v1")`.

**Key signatures:**
```solidity
// milestone 1
supply(address referral, uint256 wstethToMint, bytes params) payable returns (uint256 stv);
requestExitByWsteth(uint256 wsteth, bytes params) returns (bytes32 requestId);
finalizeRequestExit(bytes32 requestId);
wstethOf(address user) view;        // live Morpho collateral balance of the forwarder
burnWsteth(uint256 amount);
requestWithdrawalFromPool(address recipient, uint256 stv, uint256 stethShares) returns (uint256);

// milestone 2
struct LeverageParams {
    uint256 borrowWeth;
    uint256 wstethToMintFromBorrow;
    uint256 minSwapOut;            // unwind only
    uint256 minCollateralAfter;    // post-condition, caller-supplied
    uint256 maxDebtAfter;          // post-condition, caller-supplied
    uint256 deadline;
}
supplyLeveraged(address referral, uint256 wstethToMint, LeverageParams p) payable;
unwind(uint256 collateralToWithdraw, LeverageParams p);
onMorphoSupplyCollateral(uint256 assets, bytes data);
onMorphoRepay(uint256 assets, bytes data);
healthFactorOf(address user) view;  // UI-only, reads market oracle, non-authoritative
```

Callbacks must assert `msg.sender == address(MORPHO)` and that an operation is genuinely in flight
(use a transient/namespaced re-entrancy discriminator, plus the `OP_BUILD` / `OP_UNWIND` pattern from
`AaveLeverageStrategy.sol:107-108`).

`setAuthorization` should be done lazily on the forwarder's first leveraged supply.

## Tests required

`test/unit/morpho/` with a `MockMorpho` in `test/mocks/` supporting supply/borrow/repay/withdraw,
callback dispatch, and a settable price so post-condition edges are reachable. Cover:

- milestone 1: supply, exit, `wstethOf` tracks accrual, exit idempotency, pause gating, and that a
  freshly-initialized strategy is paused
- build at several leverage multiples; build that would exceed pool minting capacity reverts
- build/unwind post-conditions trip when `minCollateralAfter` / `maxDebtAfter` are violated
- unwind slippage floor via a mock swap adapter
- callback called by a non-Morpho address reverts
- callback called with no operation in flight reverts
- re-entrancy attempt through the callback
- **no wstETH or WETH left on the strategy after any call** (assert explicitly — this is the custody
  caveat)
- `setAuthorization` happens exactly once per forwarder

Plus `test/integration/morpho-leverage.test.sol` on a forked mainnet, and a Hoodi mock deployment
mirroring `script/DeployAaveMock.s.sol`.

## Acceptance criteria

- `forge build` clean, `forge fmt --check` clean.
- `FOUNDRY_PROFILE=test forge test --match-path 'test/unit/morpho/*'` all green.
- Contract under 24KB.
- Milestone 1 is independently green and committed before milestone 2 starts.
- The contract header documents the custody caveat and carries forward `AaveLeverageStrategy` notes
  0–4, adapted to Morpho.

## Non-goals — do not build these

- The deleverage keeper, health monitoring, or liquidation protection. **State explicitly in the
  contract header that these are required before mainnet and are out of scope**, the way
  `AaveLeverageStrategy` note #4 does.
- Any concrete `ISwapAdapter` implementation — depend on the interface; a mock suffices for tests.
- Rate-aware entry gating (whether the carry is currently positive). Out of scope for the contract,
  but mention it in the deploy README: as of April 2026 wstETH staked ~3.8% against ~5.5% borrow
  costs, i.e. the carry was **negative**. Leverage multiplies a spread that is not reliably positive.
- Touching or deleting `AaveLeverageStrategy.sol`. Leave it; retiring it is a separate decision.
- Mainnet deploy configs.

## Ask me before proceeding if

- You conclude the caller-supplied post-condition approach (rather than an oracle-derived health
  factor) cannot express a safe enough gate. Explain the specific failure and recommend, don't switch
  unilaterally.
- Milestone 1 already approaches the 24KB limit.
- The chosen Morpho market's liquidity looks too thin to unwind a realistic position.
