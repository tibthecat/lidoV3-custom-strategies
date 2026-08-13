# Task: implement `FluidVaultStrategy` — wstETH/ETH smart collateral on Fluid

Implement a new strategy that puts pool-minted wstETH into a **Fluid (Instadapp) vault** whose
collateral is a wstETH↔ETH LP position ("smart collateral"), so the same capital earns DEX swap fees
*and* lending yield, optionally with debt against it ("smart debt").

Read `CLAUDE.md` first (it loads automatically). Background research:
`docs/strategy-proposals/07-next-wave.md` §A3. The reference implementation for comment density and
inline design-decision notes is `src/strategy/AaveStrategy.sol`; for leverage-shaped mechanics,
`src/strategy/MorphoLeverageStrategy.sol`.

## Why this shape

This is the surviving version of the shelved Curve LP proposal (`04-curve-lp.md`). That one died
because organic fee revenue on a wstETH/ETH pair is too thin to stand alone against lending yield.
Fluid answers that objection directly: the LP position *is* the collateral, so fee income comes
**bundled with** lending yield instead of competing with it, and the pair is ETH-correlated, so it
stays congruent with our wstETH-denominated pool debt.

## Verified findings — build on these, do not re-derive

Checked against `Instadapp/fluid-contracts-public` on 2026-08-13:

- **The forwarder NFT gate clears.** Fluid vault positions are ERC-721s, and `StrategyCallForwarder`
  has no `onERC721Received` — but `VaultFactoryERC721.mint` uses `_mint`, **not** `_safeMint`, with an
  explicit source comment that this is deliberate "to allow any msg.sender to receive ERC721 without
  onERC721Received holder". No forwarder change and no core-contract change is needed.
- **The NFT is minted to `msg.sender`**, not to a `to_` parameter — `nftId_ = VAULT_FACTORY.mint(VAULT_ID, msg.sender)`
  when `nftId_ == 0`. So the forwarder that calls `operate` becomes the position owner automatically.
  This matches `AaveStrategy`'s per-user custody exactly, with no `onBehalf` indirection.
- **Ownership is enforced only on the value-extracting legs:**
  `if ((newCol_ < 0 || newDebt_ > 0) && VAULT_FACTORY.ownerOf(nftId_) != msg.sender) revert Vault__NotAnOwner;`
  Withdraw and borrow must come from the forwarder; **deposit and payback are permissionless**.
  Consequence for accounting: a third party can add collateral to a user's position from outside, so
  `wstethOf` must not be written as if our own calls are the only input. It can only ever *increase*
  collateral, so this is an accounting note, not a risk.

**Still to verify as step 0** (the above is `main`-branch T1-family source): the deployed mainnet
wstETH↔ETH smart-collateral vault is a **T2/T4** variant with its own module and a different `operate`
signature (separate token0/token1 amounts and share min/max bounds). Read the deployed vault's actual
module before writing anything, and record the exact `operate` signature, the resolver used for
position reads, and the vault type in a short comment block at the top of the strategy.

## Decisions already made — do not re-litigate

- `DECIDED:` **Position custody stays in the per-user forwarder.** The forwarder calls `operate`
  directly and owns the NFT. No strategy-held positions, no `onBehalf` indirection — the findings above
  make this possible, so take it.
- `DECIDED:` **`wstethOf` uses Lido's own conversion rate, not a market oracle.** A smart-collateral
  position's value is a pair of token amounts (wstETH + ETH) minus debt. Convert the ETH leg with
  `wstETH.getWstETHByStETH` / `getStETHByWstETH` — Lido's protocol accounting rate, which the pool
  itself already depends on everywhere — and **do not** read a DEX or Chainlink price. This keeps the
  strategy oracle-free in the sense `00-overview.md` §2.2 means it. Document the known limitation
  inline: during a stETH/ETH market de-peg this overstates the ETH leg's market value, so the pool
  rate is an accounting value, not a liquidation value.
- `DECIDED:` **All slippage bounds are caller-supplied, never computed on-chain.** Same rule
  `AaveLeverageStrategy` follows: sizing and min-outs arrive in `params`; the contract enforces them,
  it does not derive them.
- `DECIDED:` **Milestone 1 is unleveraged.** Smart collateral only, zero debt — prove the LP custody,
  valuation and exit path first. Smart *debt* (the leveraged variant) is Milestone 2 and must not be
  started until M1 is merged and green.
- `DECIDED:` **Implement `ICompositeChild` with `exitModel() == Sync`.** Fluid withdrawals settle in
  the same transaction, so `requestExitByWsteth` does the real work and `finalizeRequestExit` is
  idempotent bookkeeping — the `AaveStrategy` precedent, not the Mellow/GGV one.
- `DECIDED:` **No keeper, no auto-rebalancing, no ratio management.** If the LP drifts, the user or an
  operator acts through the ordinary entry points.

## Repo conventions you must follow

- Solidity 0.8.30, Foundry. Run `forge fmt` before finishing — CI runs `forge fmt --check`.
- Unit tests: `FOUNDRY_PROFILE=test forge test --match-path 'test/unit/fluid/*' -vvv`
- `SCREAMING_CASE` immutables/constants are intentional. Do not "fix" them.
- On Windows, run everything under WSL2.

## Architectural constraints — these cause real bugs if missed

1. Deployed behind `OssifiableProxy` by `Factory.createPoolFinish`, which calls
   `initialize(admin, pauser)`. The constructor must call `_disableInitializers()`.
2. **Use ERC-7201 namespaced storage** — follow `src/strategy/AaveLeverageStrategy.sol:139`.
   `AaveStrategy` uses plain slots; behind a proxy that is a latent upgrade hazard. Do not copy it.
3. **The strategy ships PAUSED**, and **`SUPPLY_RESUME_ROLE` is never granted by anything in `src/`.**
   The deploy script and its README must state that the timelock has to grant it and call
   `resumeSupply()`. Pause in `initialize`, **not** in the constructor — a constructor `_pauseFeature`
   pauses the implementation, not the proxy.
4. The forwarder exposes only `doCall` / `doCallWithValue` / `sendValue` / `safeTransferERC20`, with no
   callback hooks. Every Fluid interaction must be expressible as plain calls from the forwarder.
   (Verified above that this works for `operate`; re-check if M2 needs anything else.)
5. The pool's debt is **stETH shares**; `burnWsteth` needs **real wstETH** at the forwarder. The exit
   path must therefore end in raw wstETH, not in ETH and not in LP shares — if unwinding leaves an ETH
   leg, wrap it (`stETH`→`wstETH` via the pool, or WETH→ETH→pool) and document which.
6. Only the strategy proxy is allowlisted on the pool (`Factory.sol:629`); `_checkAllowList` guards
   only `_deposit` (`AllowList.sol:86`). Forwarders calling `mintWsteth` / `burnWsteth` work
   unallowlisted — do not add allowlist plumbing for forwarders. **But** if the strategy has forwarders
   call `depositETH` directly, they *do* need allowlisting — that is the constraint `CompositeStrategy`
   worked around by having the composite itself do the deposit. Follow whichever pattern your flow
   needs and say so in a comment.
7. Max leverage (M2) is bounded by the **pool** at `1/reserveRatio`, not by Fluid. The 20x/39x figures
   in Fluid's marketing are irrelevant to us — quote the ceiling from pool config.
8. Watch the 24KB limit — there is a `contract-sizes` CI workflow.

## Scope — Milestone 1 (unleveraged smart collateral)

**Interfaces** — `src/interfaces/fluid/`: `IFluidVault.sol` (the `operate` variant the deployed vault
actually uses), `IFluidVaultFactory.sol` (`ownerOf`, `mint` for reference), and a resolver interface if
position reads need one. Only the methods used.

**Contract** — `src/strategy/FluidVaultStrategy.sol` implementing `IStrategy` + `ICompositeChild`,
inheriting `AllowList`, `FeaturePausable`, `StrategyCallForwarderRegistry`.

Namespaced storage: per-user `nftId` (0 = no position), the `ExitRequest` mapping modelled on
`AaveStrategy.sol:63-76`, and any admin-set bounds.

Key signatures:
```solidity
supply(address referral, uint256 wstethToMint, bytes params) payable returns (uint256 stv);
  // params: abi.encode(uint256 ethLegAmount, uint256 minCollShares)  — caller-supplied bounds
requestExitByWsteth(uint256 wsteth, bytes params) returns (bytes32);
  // params: abi.encode(uint256 maxCollSharesBurned, uint256 minWstethOut)
finalizeRequestExit(bytes32 requestId);           // idempotent bookkeeping, Aave precedent
wstethOf(address user) view returns (uint256);    // Lido-rate valuation, see DECIDED above
previewRedeemWsteth(address user) view returns (uint256);
exitModel() pure returns (ExitModel);             // Sync
isClaimable(bytes32 requestId) view returns (bool);
nftIdOf(address user) view returns (uint256);
```
`burnWsteth`, `requestWithdrawalFromPool`, `stvOf`, `mintedStethSharesOf` and
`remainingMintingCapacitySharesOf` are near-verbatim from `AaveStrategy` — pool bookkeeping, venue
independent.

**Factory** — `src/factories/FluidVaultStrategyFactory.sol`, mirroring
`src/factories/AaveStrategyFactory.sol`. `STRATEGY_ID = keccak256("strategy.fluid-vault.v1")`.

**Deploy** — `config/*.json` + `script/DeployFluidVaultStrategy.s.sol` mirroring the Aave pair, with
the `SUPPLY_RESUME_ROLE` gotcha documented.

## Scope — Milestone 2 (smart debt / leverage)

Only after M1 is merged. Adds a debt leg against the smart collateral, still with caller-supplied
sizing and min-outs, still ending every leverage-changing call in a post-hoc health check (mirror
`MIN_HEALTH_FACTOR_WAD` from `AaveLeverageStrategy`, using Fluid's own position-health read). The
capacity ceiling stays `1/reserveRatio` from the pool.

## Tests required

`test/unit/fluid/` with a `SetupFluidVaultStrategy.sol` harness (MockDashboard-backed `StvStETHPool` +
a `MockFluidVault` / `MockFluidVaultFactory` implementing the NFT-per-position and `operate`
semantics, including the permissionless-deposit quirk). Cover:

- first supply mints an NFT to the **forwarder**, and `ownerOf` confirms it
- second supply reuses the existing `nftId` rather than minting a second position
- `wstethOf` tracks accrual on both legs, and moves correctly when the mock's Lido rate moves
- a third party depositing collateral into a user's position (permissionless leg) does not corrupt
  accounting or let anyone but the forwarder withdraw
- full and partial exit; exit ends in **raw wstETH** at the forwarder
- exit with a `minWstethOut` that cannot be met reverts rather than under-delivering
- `finalizeRequestExit` twice reverts (idempotency, Aave precedent)
- `exitModel() == Sync`, `isClaimable` true for a live request, false after finalize
- pause/resume gating, and that a freshly-initialized strategy is paused
- composite compatibility: the strategy works as a `CompositeStrategy` child alongside a second
  synchronous child

Plus a forked `test/integration/fluid.test.sol` against the **real** mainnet wstETH↔ETH vault.

**Foundry footgun:** `vm.prank` / `vm.expectRevert` are consumed by the *next* external call, so
reading a role constant or view inline in a pranked statement's arguments silently spends the prank.
Hoist into locals.

## Acceptance criteria

- `forge build` clean, `forge fmt --check` clean.
- `FOUNDRY_PROFILE=test forge test --match-path 'test/unit/fluid/*'` all green.
- Contract under 24KB.
- Every `DECIDED:` respected; no price oracle anywhere in the contract.
- The step-0 findings (vault type, exact `operate` signature, resolver) are recorded in the contract's
  header comment.
- `SUPPLY_RESUME_ROLE` gotcha documented in the deploy script.

## Non-goals — do not build these

- Fluid's plain lending (`fToken`) side — that is a router adapter, `task-09-router-venue-pack.md`.
- Any keeper, auto-rebalancer, or LP-ratio manager.
- A price oracle of any kind.
- Non-Ethereum deployments (Fluid is also on Arbitrum/Base/Polygon; out of scope).
- Mainnet deploy configs beyond mirroring the existing scripts.
- M2 before M1 is merged.

## Ask me before proceeding if

- The deployed wstETH↔ETH vault turns out to mint with `_safeMint`, use a callback, or otherwise need
  something `StrategyCallForwarder` cannot do (this contradicts the verified findings above — report
  what you found, do not work around it silently).
- An oracle-free `wstethOf` is impossible for this vault type — e.g. position reads only return share
  counts with no token-amount breakdown, and the only conversion available is a DEX quote.
- Exiting cannot be made exact-or-revert in wstETH terms.
- The vault's TVL or caps on mainnet are too small to be worth a strategy — report the numbers and
  your recommendation before building.
