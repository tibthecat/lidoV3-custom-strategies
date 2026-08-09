# 01 — Morpho Blue Leveraged Loop (`MorphoLeverageStrategy`)

**Congruent:** yes · **Exit:** synchronous · **Oracle:** none (caller-sized) · **Risk:** high ·
**Effort:** L (3–6 wks)

---

## Description

The same product as `AaveLeverageStrategy` — amplify staking yield by borrowing ETH against wstETH
collateral and restaking it — but backed by **Morpho Blue** instead of Aave v3. This is the design
Chorus One built as a proof of concept on Lido V3: using a strategy contract plus Morpho's callback
architecture, a user enters a leveraged position **in a single transaction at any target leverage**,
with gas cost constant regardless of leverage multiple.

Mechanically it keeps the correct half of `AaveLeverageStrategy`'s design (its note #0): the **build
leg mints natively** via `depositETH()` + `mintWsteth()` rather than buying wstETH on a DEX, so the
TVL actually reaches the node operator's validators and no DEX fee or liquidity depth is involved.
Only the **unwind leg** swaps, because turning wstETH back into spendable ETH atomically is
impossible — Lido's real withdrawal queue is asynchronous. That asymmetry is inherent to leveraged
LSTs, not a shortcut.

### Build flow (one transaction)

1. User calls `supplyLeveraged{value: eth}(referral, wstethToMint, targetBorrow, params)`.
2. Strategy deposits ETH → stv to the user's forwarder; mints wstETH; supplies it as Morpho
   collateral.
3. Strategy calls `morpho.supplyCollateral(marketParams, extraCollateral, onBehalf=forwarder, data)`
   with non-empty `data`, which triggers the **`onMorphoSupplyCollateral` callback** — inside the
   callback the strategy borrows WETH against the now-larger position, unwraps to ETH, deposits +
   mints wstETH again, and hands the resulting wstETH over as the collateral it promised. The
   liquidity is transferred *after* the position is credited, which is exactly what makes the
   callback route work without a flash loan.
4. Post-condition: assert the forwarder's Morpho health is above `MIN_HEALTH_FACTOR_WAD` and that
   `remainingMintingCapacitySharesOf` was respected.

### Unwind flow

Flash-borrow (or callback-borrow) WETH → `repay` the forwarder's debt → `withdrawCollateral` →
swap part of the wstETH back to WETH via the existing [`ISwapAdapter`](../../src/interfaces/ISwapAdapter.sol)
→ close the loan → leftover wstETH sits at the forwarder for `burnWsteth` / `requestWithdrawalFromPool`.

### Verified against Morpho Blue source

The four mechanics this proposal depends on were checked against `morpho-blue/src/Morpho.sol`
rather than assumed:

1. **`onMorphoSupplyCollateral` fires *before* the collateral `safeTransferFrom`.** The callback is
   invoked, and only then is `marketParams.collateralToken` pulled from the caller. Borrowing
   against just-credited collateral inside the callback and using the proceeds to fund the transfer
   is therefore the intended pattern, not a trick.
2. **The callback is invoked on `msg.sender`** — see the custody caveat below.
3. **`borrow` with `onBehalf != msg.sender` requires `_isSenderAuthorized(onBehalf)`**, i.e. one
   `setAuthorization` call. **`repay` requires no authorization at all** — so the unwind leg needs
   no approval, exactly mirroring the Aave asymmetry in `AaveLeverageStrategy` design note #3.
4. **`flashLoan` charges no fee.** It transfers out, calls back, and transfers the same amount
   back. The "no flash-loan premium" advantage below is a real saving, not a rounding difference.

### Custody caveat (consequence of point 2)

Because Morpho invokes the callback on `msg.sender` and pulls collateral from `msg.sender`, the
**strategy** must be the caller — so wstETH transits the strategy contract mid-transaction rather
than staying in the forwarder, even though the resulting Morpho position is credited to
`onBehalf = forwarder`. This is a real, if transient, deviation from the codebase's
"custody never leaves the per-user forwarder" invariant, and it is the same deviation
`AaveLeverageStrategy` already makes by being the flash-loan receiver (its design note #3). It
needs to be explicit in the contract header and checked in review: any wstETH left sitting on the
strategy at the end of a transaction is a bug, and there should be a sweep/assert to that effect.

## Advantages

- **No flash-loan premium.** Aave's `flashLoanSimple` charges a fee on every build and unwind.
  Morpho's `supplyCollateral`/`repay` callbacks give the same atomicity for free, and Morpho's own
  flash loans are feeless where a true flash is still needed. On a strategy users enter and exit
  repeatedly this is a real, recurring cost saving.
- **No credit delegation needed.** `AaveLeverageStrategy` design note #3 has to make the forwarder
  call `DEBT_WETH.approveDelegation(strategy, ...)` before the strategy can borrow in its name.
  Morpho uses a single `setAuthorization` per position manager, which is simpler, revocable, and
  covers borrow + withdraw + repay uniformly — one lazy call on first leveraged supply instead of
  per-debt-token plumbing.
- **Isolated markets contain the blast radius.** A Morpho Blue market is a fixed
  `(loan, collateral, oracle, irm, lltv)` tuple that cannot be changed by governance. Aave e-mode
  parameters, caps, and freeze status *can* be changed by Aave governance under us, which is a live
  operational risk for a strategy we've already deployed. Picking the market at construction time
  gives the same immutability the codebase already prefers (cf. `AaveStrategy`'s decision to pass
  the aToken in rather than decode `ReserveData`).
- **Reuses existing scaffolding.** `ISwapAdapter`, the `OP_BUILD`/`OP_UNWIND` discriminator pattern,
  the health-factor post-condition, and the caller-supplied-sizing philosophy all carry over from
  the WIP unchanged.
- Chorus One's public PoC de-risks the approach — this is a known-good pattern, not speculation.

## Disadvantages

- **The carry can be negative.** As of April 2026, wstETH staked ~3.8% against ~5.5% borrow costs —
  the unlooped spread was negative. Leverage multiplies a spread that is not reliably positive.
  This is the biggest honest objection to the whole category and it needs a product answer, not just
  a contract.
- **Liquidation risk is not mitigated by this design.** Same as the Aave WIP's note #4: a wstETH/ETH
  depeg or a borrow-side liquidity crunch can liquidate users, and `MIN_HEALTH_FACTOR_WAD` is a
  floor on *entry*, not protection over time. Shipping this responsibly requires an off-chain
  health monitor plus a proactive-deleverage keeper — which is arguably more work than the contract.
- **Morpho market liquidity is per-market and thinner than Aave's pooled liquidity.** A large
  position may not find borrow depth, and unwinding may not find it either.
- **Oracle dependency moves into the market, not away.** We don't read a price, but the *market* has
  a hardcoded oracle; if it misprices wstETH the position is liquidatable regardless of our code.
- **The unwind swap is a permanent MEV/slippage surface.** Inherited from the Aave design, unavoidable.
- Highest audit burden of anything in this document.

## Implementation plan

**New interfaces** — `src/interfaces/morpho/`:
- `IMorpho.sol` — `supplyCollateral`, `withdrawCollateral`, `borrow`, `repay`, `flashLoan`,
  `setAuthorization`, `position`, `market`, `MarketParams` struct, `Id`.
- `IMorphoSupplyCollateralCallback.sol`, `IMorphoRepayCallback.sol`, `IMorphoFlashLoanCallback.sol`.
- `IMorphoOracle.sol` (only for the health post-condition; see open question 2).
- Generate with `script/generate-interfaces.sh` where possible to match repo conventions.

**New contracts:**
- `src/strategy/MorphoLeverageStrategy.sol` — `IStrategy`, callback interfaces, `AllowList`,
  `FeaturePausable`, `StrategyCallForwarderRegistry`. Immutables: `POOL`, `WSTETH`, `MORPHO`,
  `WETH`, `SWAP_ADAPTER`, `MIN_HEALTH_FACTOR_WAD`, plus the full `MarketParams` (store the
  components as immutables and rebuild the struct in memory — a struct can't be `immutable`).
  Roles/features: reuse `SUPPLY_FEATURE`/`SUPPLY_PAUSE_ROLE`/`SUPPLY_RESUME_ROLE`, add
  `LEVERAGE_FEATURE` so leverage can be paused independently of plain supply.
- `src/factories/MorphoLeverageStrategyFactory.sol` — mirror `AaveStrategyFactory`; `STRATEGY_ID =
  keccak256("strategy.morpho-leverage.v1")`; `deployBytes` = `abi.encode(bool allowListEnabled)`.

**Key signatures to settle first:**
```
supply(address referral, uint256 wstethToMint, bytes params)          // plain, no leverage
supplyLeveraged(address referral, uint256 wstethToMint, LeverageParams p) payable
requestExitByWsteth(uint256 wsteth, bytes params)                     // unwinds then withdraws
onMorphoSupplyCollateral(uint256 assets, bytes data)
onMorphoRepay(uint256 assets, bytes data)
healthFactorOf(address user) view returns (uint256 wad)
```
`LeverageParams { uint256 borrowWeth; uint256 wstethToMintFromBorrow; uint256 minSwapOut; uint256 deadline; }`
— all caller-supplied, per the no-oracle principle.

**Steps:**
1. Decide Morpho-vs-Aave for leverage (see open question 1) — do this before writing code, since it
   determines whether `AaveLeverageStrategy` gets finished or retired.
2. Add interfaces + a `MockMorpho` in `test/mocks/` (supply/borrow/repay/withdraw + callback
   dispatch + a settable price, enough to drive health-factor edges).
3. Implement plain `supply`/`wstethOf`/`stvOf`/`burnWsteth`/`requestWithdrawalFromPool` first —
   these are near-copies of `AaveStrategy` and give a working supply-only Morpho strategy as an
   intermediate milestone worth shipping on its own.
4. Add `setAuthorization` lazy-init, then the build callback, then the unwind callback.
5. Health-factor post-condition helper + revert paths.
6. Tests — unit (`test/unit/morpho/`, mock-based: build at several multiples, unwind partial/full,
   health floor revert, slippage revert, callback-caller auth, re-entrancy, exit idempotency);
   integration (`test/integration/morpho-leverage.test.sol`, forked mainnet + a Hoodi mock market
   mirroring `DeployAaveMock.s.sol`).
7. `script/DeployMorphoLeverageStrategyFactory.s.sol` + `DeployMorphoLeverageStrategy.s.sol` +
   `config/hoodi-morpho.json`, `config/mainnet-morpho.json`.
8. Contract-size check — this will be the largest strategy; verify against the 24KB limit in the
   `contract-sizes` CI workflow early, not at the end.

**Out of scope but required before mainnet:** the deleverage keeper and health monitoring. Worth
writing down as an explicit non-goal in the contract header the way the Aave WIP does.

## Open questions

1. **Morpho or Aave for leverage?** Recommend Morpho, and retiring `AaveLeverageStrategy` to a
   supply-only Aave + Morpho-leverage split. Want your call before any code.
2. **Health factor without trusting an oracle.** Morpho gives `position()` and `market()`; deriving
   a health factor needs the market's oracle price. Options: (a) read the market's oracle purely for
   the post-condition — pragmatic, and the market is already trusting it; (b) have the caller pass a
   `minCollateralAfter`/`maxDebtAfter` pair and assert on raw amounts, keeping the contract fully
   oracle-free. (b) is more consistent with the WIP's note #1. Preference?
3. **Which market(s)?** One immutable market per deployment, or an admin-swappable market id? Immutable
   is safer and matches repo convention; swappable is operationally convenient if a better market
   launches. Recommend immutable + redeploy.
4. **Max leverage cap.** The WIP has none (note #4). Given §2.5 of the overview the pool's reserve
   ratio already caps it — do you want an explicit tighter cap as a second gate?
