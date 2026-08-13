# Aave v4 integration notes (Step 0 for [task-08](strategy-proposals/tasks/task-08-aave-v4.md))

Source-derived reference for the v4 ABI, written before any Solidity. Everything below was read from
contract source and then **verified against the deployed mainnet contracts**, not inferred from the
architecture write-ups.

| | |
|---|---|
| Research date | 2026-08-13 |
| Source | [`aave/aave-v4`](https://github.com/aave/aave-v4) @ `main` = `2524fe4018a42750300e114f2a8c4355df62a878` (2026-07-22); latest tag `v0.5.11` |
| On-chain verification | Ethereum mainnet, block **25,747,165** |
| Method | `cast call` against the deployed Lido spoke / Core hub / position managers. Every struct return below decoded cleanly against the interface ABI taken from the repo, including packed struct layouts — that is the evidence the deployed code matches the source read. Bytecode equality was **not** checked (no verified-source fetch). |
| Live data | [`api.aave.com/graphql`](https://api.aave.com/graphql) (public, read-only) for spoke/reserve enumeration, caps and APYs |

**Headline:** M1 is straightforward and slightly *simpler* than the v3 adapter. M2 as written in the
task is **blocked** — v4 has no flash loan at all — and the economics currently argue against building
it even after the blocker is worked around. See [§7](#7-verdict).

> ### ⏸ Outcome: task-08 paused, 2026-08-13
>
> Owner's decision after reviewing these findings: **do not build M1 or M2.** The deciding point is
> [§7](#m1--aavev4venueadapter-green-and-simpler-than-the-v3-adapter) — a supply-only Aave venue earns
> structurally 0%, and that is equally true of the **Aave v3 venue already shipped**, so adding a second
> one buys nothing. The migration-hedge argument was not enough on its own.
>
> This document stays as the completed Step 0. Whoever picks the task up later re-verifies against a
> newer tag rather than repeating the research. **Un-pause on:** wstETH becoming borrowable on a v4
> spoke, or v3 WETH borrow depth deteriorating enough to threaten the shipped leverage strategies.

---

## 1. Deployed topology

Four Liquidity Hubs on mainnet:

| Hub | Address |
|---|---|
| Core | `0xCca852Bc40e560adC3b1Cc58CA5b55638ce826c9` |
| Plus | `0x06002e9c4412CB7814a791eA3666D905871E536A` |
| Prime | `0x943827DCA022D0F354a8a8c332dA1e5Eb9f9F931` |
| Global Dollar | `0x62d63197660c080236193CA60b70E49A08E90368` |

Twelve spokes. Three carry a wstETH reserve:

| Spoke | Address | Hub | `reserveId` (wstETH) | Collateral factor | Supply cap | Supplied | Supply APY |
|---|---|---|---|---|---|---|---|
| **Lido** | `0xe1900480ac69f0B296841Cd01cC37546d92F35Cd` | Core | **0** | **95.50%** | 5,900 | 695.94 | 0% |
| Main | `0x94e7A5dCbE816e498b89aB752661904E2F56c485` | Core | 1 | 80.00% | 15,000 | 8,021.11 | 0% |
| Bluechip | `0x973a023A77420ba610f06b3858aD991Df6d85A08` | Prime | 3 | 85.50% | 14,000 | 4,258.29 | 0% |

The **Lido spoke is the correlated-asset ("e-mode") spoke** the task was looking for, and it is live.
There is no e-mode *flag* in v4 — a correlated pair is expressed as a dedicated spoke with only the
two reserves on it:

```
reserveId 0 = wstETH  assetId 1  suppliable  collateral  NOT borrowable   cap 5,900 wstETH
reserveId 1 = WETH    assetId 0  borrowable  NOT suppliable  NOT collateral  cap 4,800 WETH
```

Raw on-chain reads (block 25,747,165):

```
spoke.getReserve(0)              → (0x7f39C581…E2Ca0, 0xCca852Bc…26c9, assetId 1, 18, collateralRisk 0, flags 8,  dynKey 0)
spoke.getReserve(1)              → (0xC02aaA39…56Cc2, 0xCca852Bc…26c9, assetId 0, 18, collateralRisk 0, flags 12, dynKey 0)
spoke.getReserveConfig(0)        → (0, paused false, frozen false, borrowable false, receiveShares true)
spoke.getReserveConfig(1)        → (0, paused false, frozen false, borrowable true,  receiveShares true)
spoke.getDynamicReserveConfig(0,0) → (collateralFactor 9550, maxLiquidationBonus 10100, liquidationFee 1000)
spoke.getLiquidationConfig()     → (targetHF 1.0137e18, hfForMaxBonus 0.99e18, bonusFactor 10000 bps)
spoke.MAX_USER_RESERVES_LIMIT()  → 65535
spoke.ORACLE()                   → 0x664D73b6C3591333Fd79510f7ce9ef81228824F5
hub.getAssetId(wstETH)           → 1
hub.getAssetId(WETH)             → 0
```

Note `maxLiquidationBonus = 10100` is BPS-offset — `10000` means a 0.00% bonus, so this is a **1.00%**
max liquidation bonus, with a 10% protocol fee taken out of it.

---

## 2. Supply / withdraw / borrow / repay — exact signatures

All four live on the **Spoke**, from
[`src/spoke/interfaces/ISpoke.sol`](https://github.com/aave/aave-v4/blob/main/src/spoke/interfaces/ISpoke.sol).
There is no `Pool`, no `asset` argument, and no `referralCode`:

```solidity
function supply(uint256 reserveId, uint256 amount, address onBehalfOf) external returns (uint256 shares, uint256 assets);
function withdraw(uint256 reserveId, uint256 amount, address onBehalfOf) external returns (uint256 shares, uint256 assets);
function borrow(uint256 reserveId, uint256 amount, address onBehalfOf) external returns (uint256 shares, uint256 assets);
function repay(uint256 reserveId, uint256 amount, address onBehalfOf) external returns (uint256 shares, uint256 assets);
```

Semantics that differ from v3 and that the adapter has to get right (all four carry
`nonReentrant onlyPositionManager(onBehalfOf)`):

- **Caller must be `onBehalfOf` or an approved, governance-active position manager for it.** There is
  no permissionless supply-on-behalf and — unlike v3 — no permissionless *repay*-on-behalf.
- **`supply` pulls from `msg.sender`, not from `onBehalfOf`**, and forwards straight to the Hub:
  `IERC20(reserve.underlying).safeTransferFrom(msg.sender, address(reserve.hub), amount)`. So the
  ERC-20 **approval target is the Spoke**, even though the tokens land in the Hub.
- **`withdraw` and `borrow` send the assets to `msg.sender`, not to `onBehalfOf`.** There is no `to`
  parameter anywhere. For our adapter this is harmless — the forwarder is both caller and holder — but
  it means any future "withdraw to a third party" needs an extra transfer leg.
- **`withdraw` clamps rather than reverts**:
  `withdrawnAmount = min(amount, hub.previewRemoveByShares(assetId, suppliedShares))`, so
  `type(uint256).max` is the idiomatic full exit and an over-large amount is *not* an error.
- **Supply does not enable collateral.** `setUsingAsCollateral(reserveId, bool, onBehalfOf)` is a
  separate opt-in call. This is very good for M1: a supply-only position is never collateral, so
  `withdraw` skips the health-factor branch entirely and cannot revert on health.

`Spoke.supply` reverts when the Hub-level per-spoke `addCap` is exceeded — the venue can go "full",
which the router must tolerate as a normal failure mode rather than a bug.

### Hub primitives (background, not called by us)

The Spoke moves value with `add` / `remove` / `draw` / `restore` on
[`IHubBase`](https://github.com/aave/aave-v4/blob/main/src/hub/interfaces/IHubBase.sol) — all
`onlySpoke`, so nothing in our code path touches the Hub directly except views:

```solidity
function add(uint256 assetId, uint256 amount) external returns (uint256);
function remove(uint256 assetId, uint256 amount, address to) external returns (uint256);
function draw(uint256 assetId, uint256 amount, address to) external returns (uint256);
function restore(uint256 assetId, uint256 drawnAmount, PremiumDelta calldata premiumDelta) external returns (uint256);
```

---

## 3. Reading a position balance (the `aToken.balanceOf` equivalent)

**There is no aToken and no position token.** The lending Spoke keeps internal share accounting:

```solidity
struct UserPosition { uint120 drawnShares; uint120 premiumShares; int200 premiumOffsetRay; uint120 suppliedShares; uint32 dynamicConfigKey; }
```

The balance read is a **single view that already returns underlying units** — no conversion call is
needed on our side:

```solidity
function getUserSuppliedAssets(uint256 reserveId, address user) external view returns (uint256); // ← this is balanceOf
function getUserSuppliedShares(uint256 reserveId, address user) external view returns (uint256);
```

So the adapter is `positionToken() == address(0)` — the same shape
[`MorphoVenueAdapter`](../src/strategy/adapters/MorphoVenueAdapter.sol) already uses, and
`ILendingVenueAdapter` explicitly allows.

**On monotonicity** (the task's third "ask me first" trigger — it does not fire, with one caveat):

- The share→asset conversion is `toAddedAssetsDown(shares)` against an index that only grows with
  accrued interest. It is currently exactly 1:1 — `getReserveSuppliedAssets(0)` and
  `getReserveSuppliedShares(0)` both return `695944568678798510805`, i.e. the wstETH index has never
  moved, because nobody borrows wstETH.
- `getUserSuppliedAssets` reverts only on `ReserveNotListed`. Reserves are add-only (`addReserve`,
  never removed), and views ignore the paused/frozen flags, so with a `reserveId` fixed at construction
  this read cannot start reverting.
- **Caveat I could not fully close:** v4 has explicit bad-debt machinery (`Spoke.reportDeficit` →
  `Hub.eliminateDeficit`). `eliminateDeficit` burns *the covering spoke's* added shares rather than
  writing down individual supplier balances, so a supplier's `getUserSuppliedAssets` should not fall —
  but it is a governance-`restricted` path and I did not trace every branch. Worth an explicit
  integration-test assertion rather than a comment.

---

## 4. Flash loans — **v4 has none**

Nothing in `aave/aave-v4` implements a flash loan. `rg -i flash` over the whole repository — `src/`,
`tests/`, `scripts/`, `docs/` — returns **zero matches**. There is no `IFlashLoanReceiver`, no
`executeOperation`, no ERC-3156, no premium constant, and no callback of any kind on the Hub or the
Spoke. The narrative sources are unhelpfully vague here (the marketing pages talk about flash loans in
the Aave *ecosystem*, which is v3), so treat the repo as authoritative: **the primitive is not there.**

This is the hard blocker for M2 as specified. `AaveLeverageStrategy` builds leverage inside an Aave v3
`flashLoanSimple` callback; there is nothing to port that onto.

It is workable but it is a design change, not a port. Options, in the order I'd rank them:

1. **Flash-borrow WETH from Aave v3** (`FLASHLOAN_PREMIUM_TOTAL()` reads `5`, i.e. **0.05%**) and build
   the position on v4. Odd-looking, but v3 is already a dependency and the fee is on the flash notional,
   not the position.
2. **Use Morpho's callbacks.** Note [`MorphoLeverageStrategy`](../src/strategy/MorphoLeverageStrategy.sol)
   does not actually take a flash loan — it uses `onMorphoSupplyCollateral` / `onMorphoRepay`, which are
   fee-free re-entrancy points inside a Morpho call. That trick is Morpho-specific and has no v4 analogue.
3. **Iterative loop, no flash funding.** deposit → mint → supply → borrow → repeat. No third-party
   dependency at all, but N× the gas and a partially-built position if a step fails mid-way.

Whichever is chosen, it is a decision above my pay grade for this task — see [§8](#8-questions-for-you).

---

## 5. Credit delegation — yes, and it is *better* than v3's

v4's equivalent of `approveDelegation` on a variable debt token is the **`TakerPositionManager`**, a
canonical contract that ships with the protocol and is registered by governance on every spoke:

```solidity
function approveBorrow(address spoke, uint256 reserveId, address spender, uint256 amount) external;
function borrowOnBehalfOf(address spoke, uint256 reserveId, uint256 amount, address onBehalfOf) external returns (uint256, uint256);
function borrowAllowance(address spoke, uint256 reserveId, address owner, address spender) external view returns (uint256);
// plus the withdraw-side mirror: approveWithdraw / withdrawOnBehalfOf / withdrawAllowance
```

`type(uint256).max` is an infinite approval that is never decremented — the same convention
`AaveLeverageStrategy` already relies on for `approveDelegation`. The caller receives the borrowed
assets, which is exactly what the strategy needs when it is the one assembling the position.

**Two gates, both satisfiable, but note the second one carefully.** Delegation requires:

1. the forwarder to approve the manager on the spoke — `spoke.setUserPositionManager(TPM, true)`,
   permissionless, one call, grantable lazily on first leveraged supply exactly like v3's delegation; and
2. the manager itself to be **governance-activated** on that spoke (`isPositionManagerActive`).

Gate 2 is why the strategy must route through the *canonical* `TakerPositionManager` and cannot simply
delegate to itself: **a bespoke position-manager contract of ours would need an Aave governance vote.**
Routing through the canonical one avoids that entirely.

Position managers registered and **active** on the Lido spoke (all five verified `active == true`
on-chain; the three unnamed ones identified by probing for their selectors in the deployed bytecode):

| Contract | Address | Identified by |
|---|---|---|
| `GiverPositionManager` | `0x17A54b8d6D9C68e7fa1C7112AC998EA1BA51d11e` | has `supplyOnBehalfOf`, `repayOnBehalfOf` |
| `ConfigPositionManager` | `0x51305839CE822a7b4b12AA7D86eA7005052d575c` | neither taker nor giver selectors |
| **`TakerPositionManager`** | `0x6c044c0D3801499bCAbfAd458B70880bc518e9F7` | has `borrowOnBehalfOf`, `withdrawOnBehalfOf`, `approveBorrow`; `BORROW_PERMIT_TYPEHASH` and `WITHDRAW_PERMIT_TYPEHASH` both answer |
| `NativeTokenGateway` | `0xe68ab4F90Fe026B9873F5F276eD2d7efBbbE42Be` | API-named "Aave Native Gateway" |
| `SignatureGateway` | `0xfbC184337Dc6595D8bf62968Bda46e7De7AF9c3d` | API-named "Aave Signature Gateway" |

**M2 also needs the Giver side.** Because v4 removed permissionless repay-on-behalf, the strategy
repaying the forwarder's debt during unwind must go through `GiverPositionManager.repayOnBehalfOf` —
which means the forwarder has to approve *two* managers, not one. That is one extra lazily-granted
call, not a design problem, but it is easy to miss when porting.

---

## 6. Constraint 4 (`StrategyCallForwarder` custody) — **clears**

No NFT, no callback, nothing the forwarder must receive:

- Positions are `mapping(user => mapping(reserveId => UserPosition))` inside the Spoke. Nothing is
  minted to the holder.
- `rg 'onERC721Received|onERC1155Received|IERC3156|onFlashLoan|executeOperation'` over `src/` matches
  only OpenZeppelin's `IERC721Errors` in `src/dependencies/` — dead vocabulary, no live hook.
- The only tokenized surface is `TokenizationSpoke`, an **ERC-4626** wrapper over a single Hub asset.
  It is a *different product* from the lending spokes (deposit-only, no collateral, no borrowing) and
  we do not need it — but if it ever becomes attractive it is plain ERC-20/4626 and equally safe for
  the forwarder.

So the forwarder needs no changes, and neither does `ILendingVenueAdapter`, `IStrategy` or
`LendingRouterStrategy`. The task's fourth "ask me first" trigger does not fire.

---

## 7. Verdict

### M1 — `AaveV4VenueAdapter`: **green, and simpler than the v3 adapter**

The whole adapter, modulo NatSpec:

```solidity
asset()          → WSTETH
positionToken()  → address(0)                                    // internal accounting, like MorphoVenueAdapter
supplyCalls()    → [ wsteth.approve(SPOKE, amount),              // approval target is the SPOKE
                     spoke.supply(RESERVE_ID, amount, holder) ]  // holder == the forwarder == msg.sender
withdrawCalls()  → [ spoke.withdraw(RESERVE_ID, amount, holder) ] // assets land at msg.sender == holder
balanceOf(h)     → spoke.getUserSuppliedAssets(RESERVE_ID, h)
```

Constructor takes `(wsteth, spoke, reserveId)` — following `AaveVenueAdapter`'s precedent of passing
addresses in rather than deriving them, which v4 makes *more* important since `reserveId` is spoke-local
and reused across spokes (wstETH is `0` on Lido, `1` on Main, `3` on Bluechip).

**One thing to decide, and it is a product decision, not a technical one: the v4 venue earns nothing —
and neither does the v3 venue we already ship.**

wstETH supply APY on v4 is **0% on all three spokes**: `borrowable == false` on every wstETH reserve,
and the Hub only pays suppliers out of borrower interest. This is *not* a v4 regression. Decoding Aave
v3's `ReserveConfigurationMap` for wstETH on mainnet gives **`borrowingEnabled` (bit 58) = `0`** (WETH,
for contrast, reads `1`). **wstETH is a collateral-only asset on Aave in both versions, by design.**
v3's `currentLiquidityRate` of `5.68e19 / 1e27` ≈ 0.0000057% is legacy dust from accrued index, not a
live rate.

The consequence is worth stating plainly, because it applies to the shipped v3 integration too. The
strategy mints wstETH against a **stETH-share-denominated** liability (constraint 6) and supplies it;
asset and debt both track staking yield, so they cancel, and what is left is the venue's supply APY.
On Aave that is structurally zero. Compare
[`MorphoVenueAdapter`](../src/strategy/adapters/MorphoVenueAdapter.sol), which supplies wstETH as a
market's **loan token** — i.e. lends it to real borrowers — and therefore can earn. That is an
Aave-vs-Morpho distinction, not a v3-vs-v4 one.

So the case for M1 rests on two arguments, of unequal strength:

- **Weak — "it is the collateral slot for leverage."** True, but the only consumer is M2, which is
  blocked ([§4](#4-flash-loans--v4-has-none)) *and* currently negative-carry
  ([§7b](#m2--aavev4leveragestrategy-do-not-start)). That is an option we may never exercise.
- **Stronger — migration hedge.** If v3 liquidity keeps draining to v4, the v3 collateral slot degrades
  (thinner WETH borrow depth, worse rates) and the router has no v4 alternative registered. The adapter
  is ~80 lines, stateless, unprivileged and holds no funds — cheap insurance.

**Recommendation: build M1 as insurance, not as a yield venue, and say so in the deploy README** so
nobody deploys it expecting a return. Declining to spend the days right now is also defensible; the
signal that should flip it is v3 WETH borrow depth actually deteriorating, which is measurable and
worth a periodic check rather than a guess.

Which spoke to register cannot be settled on yield, since all three pay 0%. What differs is collateral
terms and depth:

| Spoke | CF | Headroom | Reads as |
|---|---|---|---|
| **Lido** | 95.5% | 5,204 wstETH | Correlated-pair spoke — only wstETH + WETH on it. Built for our exact shape. |
| Main | 80.0% | 6,979 wstETH | General-purpose, broadest asset set |
| Bluechip | 85.5% | 9,742 wstETH | On the Prime hub, not Core |

Collateral factor only matters if something borrows against the position. Given the whole rationale is
"hold the collateral slot open", take the slot with the best collateral terms: **register the Lido
spoke.** It is also the one M2 would use if it ever unblocks, so the position never has to relocate.
`reserveId` is spoke-local (wstETH is `0` on Lido, `1` on Main, `3` on Bluechip), so it is a constructor
argument — a second adapter under a different `venueId` costs one more deploy, nothing more.

### M2 — `AaveV4LeverageStrategy`: **do not start**

Two independent reasons, either sufficient:

**(a) The flash-loan primitive does not exist** ([§4](#4-flash-loans--v4-has-none)). The task says to
preserve `AaveLeverageStrategy`'s design decisions verbatim; the central one is not preservable. Every
workaround is a real design change needing a decision.

**(b) The carry is negative right now.** Measured at block 25,747,165:

| | |
|---|---|
| stETH APR (Lido `eth-api.lido.fi`, ts 1786623743) | **2.20%** |
| WETH borrow APY, v4 Lido spoke | **2.556%** |
| WETH borrow APR, Aave v3 mainnet | **2.105%** |
| ⇒ carry on v4 | **−0.36pp** |
| ⇒ carry on v3 | **+0.10pp** |

[`07-next-wave.md`](strategy-proposals/07-next-wave.md) §Macro assumed ~2.6% staking vs ~1.5% borrow
for **+1.1pp**. Neither leg holds: staking yield is lower and borrow is higher, and v4's borrow is the
*more expensive* of the two venues. A leverage strategy on v4 today would lose money on every loop
before gas — and the same table says loops need staking to beat borrow by ~1–1.5pp to clear.

These are spot rates at one block and variable rates move; this is an argument for **re-measuring
before building**, not a permanent verdict. But it does mean M2's value is currently negative and the
work required is larger than the task assumed.

**The caps are not the problem** — the task asked specifically, and they are fine:

| | Cap | Used | Headroom |
|---|---|---|---|
| wstETH supply (Lido spoke) | 5,900 | 695.94 | **5,204 wstETH** |
| WETH borrow (Lido spoke) | 4,800 | 467.33 | **4,332 WETH** |

CF 95.5% implies ~22x on venue terms. Per constraint 8 our ceiling is `1/reserveRatio` from pool config
regardless, so that number should never appear in our NatSpec.

---

## 8. Questions for you

Task §"Ask me before proceeding if" fires on the flash-loan finding. Nothing blocks M1.

1. **M2 flash funding.** v4 has no flash loan. Flash-borrow from v3 at 0.05% / iterate without flash
   funding / something else — or drop M2 for now? My recommendation is to drop it on the economics
   ([§7b](#m2--aavev4leveragestrategy-do-not-start)) and revisit when the carry turns, rather than
   spend the design decision on a strategy that currently loses money.
2. **Which spoke does M1 register?** Lido (CF 95.5%) vs Main (CF 80%) vs Bluechip (CF 85.5%, Prime hub).
   I'd take Lido — best collateral terms, and the one M2 would reuse.
3. **Is M1 worth building at all, given it earns nothing?** wstETH is collateral-only on Aave in *both*
   versions, so the venue is a liquidity-migration hedge, not a yield source — and the leverage strategy
   that would consume the collateral slot is blocked. Confirm you want it on the insurance argument, and
   the script README and NatSpec should say that rather than implying a return.
