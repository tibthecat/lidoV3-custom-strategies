# Task: implement `SymbioticStrategy` — wstETH collateral / restaking

Implement a new strategy for this repo that deposits a user's minted wstETH into a curated Symbiotic
vault, earning a collateral/restaking premium, with an epoch-bounded two-step exit.

Read `CLAUDE.md` first (it loads automatically). Background research, optional but useful:
`docs/strategy-proposals/05-symbiotic-restaking.md`.

## Mechanism

Supply ETH → stv → mint wstETH → `vault.deposit(onBehalfOf = forwarder, amount)`; the vault's active
shares accrue to the user's forwarder. Exit is two-step: `vault.withdraw(claimer = forwarder, amount)`
queues the amount for the *next* epoch, then `vault.claim(recipient = forwarder, epoch)` once that
epoch has elapsed.

wstETH is roughly 64% of all collateral on Symbiotic, so this is a mature venue for this asset
specifically.

## Decisions already made — do not re-litigate

- `DECIDED:` **Target Symbiotic Core V1, not V2.** V2 launched 1 July 2026 and repositioned toward
  collateral markets, routing idle vault capital into Aave/Morpho. Two reasons to stay on V1: five
  weeks of production life is not enough to underwrite a strategy custodying user funds with slashing
  exposure; and V2's headline benefit (Aave/Morpho base yield on idle capital) is something we can
  reach directly and more transparently via the lending-router strategy. Paying Symbiotic's risk
  surface to reach Aave yield indirectly is a worse trade. **Pin interfaces to V1 explicitly.**
- `DECIDED:` **One immutable vault address per deployment**, passed at construction. No admin-settable
  vault, no multi-vault registry.
- `DECIDED:` **Rewards are claim-and-hold in v1.** Reward tokens are network-specific and may need
  swaps; auto-compounding is out of scope. Rewards accumulate in the forwarder and the user withdraws
  them manually.
- `DECIDED:` **`wstethOf` reads `activeBalanceOf` live**, matching `AaveStrategy`'s decision to read a
  live aToken balance rather than a mint-time snapshot. This means **`wstethOf` can decrease** when
  slashing occurs — that is correct and intended. See the constraint below.

## Repo conventions you must follow

- Solidity 0.8.30, Foundry. Run `forge fmt` before finishing — CI runs `forge fmt --check`.
- Unit tests: `FOUNDRY_PROFILE=test forge test --match-path 'test/unit/symbiotic/*' -vvv`
- `SCREAMING_CASE` immutables/constants are intentional (`foundry.toml [profile.lint]` disables the
  mixed-case lints). Do not "fix" them.
- On Windows, run everything under WSL2.
- `src/strategy/AaveStrategy.sol` is the commented reference for supply and pool-level operations.
  **`src/strategy/MellowStrategy.sol` is the reference for the async exit shape** — it does the real
  work in `finalizeRequestExit`, and splits `SUPPLY_FEATURE` / `REDEEM_FEATURE` pausing. Follow it.

## Architectural constraints — these cause real bugs if missed

1. Deployed behind `OssifiableProxy` by `Factory.createPoolFinish`, which calls
   `initialize(admin, pauser)`. Constructor must call `_disableInitializers()`.
2. **Use ERC-7201 namespaced storage** — follow `src/strategy/AaveLeverageStrategy.sol:139`.
   `AaveStrategy.sol:75-76` uses plain slots behind a proxy; a latent upgrade hazard, **do not copy
   it**.
3. **The strategy ships PAUSED.** Constructor calls `_pauseFeature(SUPPLY_FEATURE)`, and `Factory`
   grants only `DEFAULT_ADMIN_ROLE` and `SUPPLY_PAUSE_ROLE` — **`SUPPLY_RESUME_ROLE` is never granted
   by anything in `src/`.** Document in the deploy script that the timelock must grant it and call
   `resumeSupply()`.
4. **Slashing is a principal-loss mechanism that the pool's debt does not track.** If a network
   slashes, the user's wstETH shrinks but their minted stETH-share debt does **not**. They then cannot
   repay in full from strategy proceeds, and the shortfall hits their stv principal. The contract
   cannot prevent this. **Document it prominently in the contract header** and make sure the test
   suite demonstrates it (see tests).
5. **`wstethOf` is non-monotonic here** — the first strategy in this repo where that is true. Do not
   add any caching, snapshotting, or "max seen" logic that assumes it only grows.
6. `finalizeRequestExit` is **fail-until-ready**, unlike `AaveStrategy`'s idempotent bookkeeping
   version. It must revert `NotYetClaimable` before the epoch elapses, and expose an
   `isClaimable(requestId)` view plus a `claimableAt(requestId)` timestamp so front-ends don't submit
   doomed transactions.
7. `StrategyCallForwarder` has no callback hooks and no `onERC721Received` / `onERC1155Received`.
   Confirm the Symbiotic vault only ever transfers plain ERC20s to the holder.
8. Only the strategy proxy is allowlisted on the pool (`Factory.sol:629`); `_checkAllowList` guards
   only `_deposit` (`AllowList.sol:86`), so forwarders calling `mintWsteth` work unallowlisted.
9. Watch the 24KB contract size limit.

## Scope — build this

**Interfaces** — `src/interfaces/symbiotic/` (V1):
- `ISymbioticVault.sol` — `deposit(address onBehalfOf, uint256 amount)`,
  `withdraw(address claimer, uint256 amount)`, `claim(address recipient, uint256 epoch)`,
  `claimBatch(address recipient, uint256[] epochs)`, `activeBalanceOf(address)`, `currentEpoch()`,
  `epochDuration()`, `epochAt(uint48 timestamp)`, `collateral()`,
  `isWithdrawalsClaimed(uint256 epoch, address account)`.
- `ISymbioticSlasher.sol` — views only, for a `maxSlashableOf` disclosure view.
- `ISymbioticRewards.sol` (`IDefaultStakerRewards`) — claim only.

**Contracts:**
- `src/strategy/SymbioticStrategy.sol` — implements `IStrategy`, inherits `AllowList`,
  `FeaturePausable`, `StrategyCallForwarderRegistry`.
  Immutables: `POOL`, `WSTETH`, `SYMBIOTIC_VAULT`, `REWARDS_DISTRIBUTOR`.
  Features: `SUPPLY_FEATURE` + `WITHDRAW_FEATURE` (mirroring Mellow's two-feature split).
  **The constructor must assert `SYMBIOTIC_VAULT.collateral() == address(WSTETH)`** — cheap, and
  catches a catastrophic misconfiguration at deploy time.
- `src/factories/SymbioticStrategyFactory.sol` — mirror `src/factories/AaveStrategyFactory.sol`.
  `STRATEGY_ID = keccak256("strategy.symbiotic.v1")`;
  `deployBytes = abi.encode(bool allowListEnabled, address vault)`.

**Key signatures:**
```solidity
supply(address referral, uint256 wstethToMint, bytes params) payable returns (uint256 stv);
  // deposit(onBehalfOf = forwarder, amount); no slippage, no minOut needed
requestExitByWsteth(uint256 wsteth, bytes params) returns (bytes32 requestId);
  // vault.withdraw(claimer = forwarder, wsteth); store { user, wsteth, epoch, finalized }
finalizeRequestExit(bytes32 requestId);
  // reverts NotYetClaimable if currentEpoch() <= request.epoch; else vault.claim(forwarder, epoch)
isClaimable(bytes32 requestId) view returns (bool);
claimableAt(bytes32 requestId) view returns (uint256 timestamp);
wstethOf(address user) view returns (uint256);      // vault.activeBalanceOf(forwarder), slashing-aware
maxSlashableOf(address user) view returns (uint256); // worst-case exposure, disclosure only
claimRewards(address user, bytes data);              // claim-and-hold
```
`burnWsteth`, `requestWithdrawalFromPool`, `stvOf`, `mintedStethSharesOf` and
`remainingMintingCapacitySharesOf` are near-verbatim copies from `AaveStrategy`.

Support **multiple concurrent exit requests per user across different epochs**, and a batch claim.

## Tests required

`test/unit/symbiotic/` with a `MockSymbioticVault` in `test/mocks/`. The mock **must** support epoch
advancement and a `slash(account, amount)` test hook — slashing behaviour is the entire risk story.
Cover:

- deposit / withdraw / claim happy path
- claim before the epoch elapses reverts `NotYetClaimable`; after it, succeeds
- `isClaimable` / `claimableAt` agree with actual claim behaviour
- multiple concurrent requests spanning different epochs; batch claim
- **slashing mid-position → `wstethOf` drops → `burnWsteth` of the full minted amount fails, and the
  shortfall against `mintedStethSharesOf` is observable.** This is the most important test in the
  suite — it demonstrates constraint 4.
- `wstethOf` non-monotonicity asserted explicitly
- constructor reverts if the vault's collateral is not wstETH
- exit idempotency, pause gating for both features, and that a freshly-initialized strategy is paused

Plus `test/integration/symbiotic.test.sol` on a forked mainnet against a real curated vault, and a
Hoodi mock deployment mirroring `script/DeployAaveMock.s.sol` (Symbiotic has no Hoodi deployment).

## Acceptance criteria

- `forge build` clean, `forge fmt --check` clean.
- `FOUNDRY_PROFILE=test forge test --match-path 'test/unit/symbiotic/*'` all green.
- Contract under 24KB.
- Contract header documents the slashing risk (constraint 4) and the non-monotonic `wstethOf`.
- Deploy README documents the **combined** exit latency: Symbiotic epoch + the pool's own
  `WithdrawalQueue`. Users should see one number, not two.

## Non-goals — do not build these

- Symbiotic Core V2 support.
- Reward auto-compounding or reward→wstETH swaps.
- A multi-vault registry or curator switching.
- Slashing insurance, or any attempt to hedge slashing.
- Per-strategy minting caps. (Reducing the cap would leave repayment headroom against slashing, but
  it is a `StvStETHPool` change and is being scoped separately. Note the desire in the header; do not
  implement it.)
- Mainnet deploy configs.

## Ask me before proceeding if

- The V1 vault interface has materially changed or V1 curated wstETH vaults appear unmaintained post-V2
  pivot. Report what you find and recommend before switching to V2 — that decision is mine.
- The vault's reward path requires the holder to implement a callback or receive a non-ERC20 token
  (constraint 7 would then be violated).
