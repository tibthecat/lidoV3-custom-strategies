# Task: implement `LendingRouterStrategy` — multi-venue wstETH lending

Implement a new strategy for this repo that generalises the existing `AaveStrategy` from "supply
wstETH to Aave" to "supply wstETH to whichever of N admin-whitelisted lending venues is configured",
with the ability to migrate a user's position between venues.

Read `CLAUDE.md` first (it loads automatically). Background research, optional but useful:
`docs/strategy-proposals/02-lending-router.md`.

## Why this shape

The contract does **not** decide where funds go. It enforces that funds only ever sit in an
admin-whitelisted venue and exposes a `rebalance` entry point that a keeper or the user calls with an
explicit source and destination. Rate intelligence stays off-chain; the contract provides the safety
rails. This matches the codebase's existing aversion to on-chain oracles and rate logic.

## Decisions already made — do not re-litigate

- `DECIDED:` **Venues at launch: Aave v3 and Morpho Blue only.** Euler/Fluid/Spark come later once the
  adapter pattern has been audited.
- `DECIDED:` **Adapters return calldata, they do not execute.** An adapter is a stateless, immutable
  contract with view functions returning `Call[]` arrays that the *user's forwarder* executes. This
  keeps custody in the forwarder and keeps adapters unprivileged.
- `DECIDED:` **A user may hold positions in multiple venues simultaneously.** Needed because a single
  venue's supply cap can bind. `wstethOf` sums across venues.
- `DECIDED:` **Users can always rebalance their own position without a role.** `REBALANCE_ROLE` is
  only required to rebalance *someone else's* position (the keeper case).
- `DECIDED:` **No automatic rate comparison on-chain.** Do not read or compare venue APYs in Solidity.
- `DECIDED:` **Rebalance gas is operator-subsidised; the contract does not charge for it.** The
  operator runs the `REBALANCE_ROLE` keeper as an ordinary funded EOA/relayer, and gas is paid the
  normal EVM way by whoever calls `rebalance`/`rebalanceBatch`. This needs **zero new contract
  logic** — no fee, no skim, no reimbursement accounting. Rejected alternatives: (a) user-pays-only,
  which the proposal doc's own Disadvantages section already flags as degrading the strategy to
  "whatever venue [the user] entered on" for most users — that defeats the reason to build a router
  instead of shipping another `AaveStrategy`; (b) an on-chain fee/skim to fund a reimbursement pool,
  which would make the contract reason about gas cost and reintroduces exactly the on-chain
  rate/economic logic the "no automatic rate comparison" decision above deliberately avoids. No
  strategy in this repo charges fees today (`AaveStrategy`, `MellowStrategy`, `GGVStrategy` all don't),
  so this keeps `LendingRouterStrategy` consistent with that.
  The one on-chain consequence: since the operator now eats keeper gas unconditionally, a
  compromised or buggy keeper can grief the *operator's* budget by repeatedly rebalancing (the
  "Trusted keeper" risk the proposal doc already flags). Bound it with a per-user cooldown on
  **keeper-initiated** rebalances only — see architectural constraint 8 below. Self-rebalance
  (`_msgSender() == user`) is exempt; a user can only grief themselves.

## Repo conventions you must follow

- Solidity 0.8.30, Foundry. Run `forge fmt` before finishing — CI runs `forge fmt --check`.
- Unit tests: `FOUNDRY_PROFILE=test forge test --match-path 'test/unit/lending-router/*' -vvv`
- `SCREAMING_CASE` immutables/constants are intentional (`foundry.toml [profile.lint]` disables the
  mixed-case lints). Do not "fix" them.
- On Windows, run everything under WSL2.
- Follow `src/strategy/AaveStrategy.sol` — it is the fully-commented reference implementation. Match
  its comment density and its habit of documenting *design decisions* inline.

## Architectural constraints — these cause real bugs if missed

1. The strategy is deployed behind `OssifiableProxy` by `Factory.createPoolFinish`, which calls
   `initialize(admin, pauser)`. The constructor must call `_disableInitializers()`.
2. **Use ERC-7201 namespaced storage** for all new storage — follow
   `src/strategy/AaveLeverageStrategy.sol:139`. Note `AaveStrategy` uses plain storage slots
   (`AaveStrategy.sol:75-76`); behind a proxy that is a latent upgrade hazard. **Do not copy that
   part.**
3. **The strategy ships PAUSED.** The constructor calls `_pauseFeature(SUPPLY_FEATURE)`, and
   `Factory` grants only `DEFAULT_ADMIN_ROLE` and `SUPPLY_PAUSE_ROLE` — **`SUPPLY_RESUME_ROLE` is
   never granted by anything in `src/`.** Your deploy script and its README must state that the
   timelock has to grant `SUPPLY_RESUME_ROLE` and call `resumeSupply()` before the strategy works.
4. Per-user custody is `StrategyCallForwarder` — `Ownable` + `ReentrancyGuard`, exposing only
   `doCall` / `doCallWithValue` / `sendValue` / `safeTransferERC20`. It has **no callback hooks and no
   `onERC721Received` / `onERC1155Received`**. If a venue `safeTransferFrom`s an NFT or 1155 to the
   position holder, it reverts. Verify per adapter.
5. The pool's debt is denominated in **stETH shares**; `burnWsteth` requires **real wstETH** at the
   forwarder. Both launch venues are wstETH-in/wstETH-out, so this holds — but any future adapter
   must preserve it.
6. Only the strategy proxy is allowlisted on the pool (`Factory.sol:629`), and `_checkAllowList`
   guards only `_deposit` (`AllowList.sol:86`). Forwarders calling `mintWsteth` / `burnWsteth`
   therefore work without being allowlisted. Do not add allowlist plumbing for forwarders.
7. Watch the 24KB contract size limit — there is a `contract-sizes` CI workflow.
8. **Rate-limit keeper-initiated rebalances.** Add an admin-settable `minRebalanceInterval`
   (`VENUE_MANAGER_ROLE`) and a `mapping(address user => uint256) lastKeeperRebalanceAt` in the
   namespaced storage struct. Enforce the cooldown inside `rebalance`/`rebalanceBatch` only when
   `_msgSender() != user`; self-service calls are exempt. This is the mitigation for the rebalance-gas
   decision above — it caps a compromised keeper's ability to burn the operator's gas budget, not a
   limiter on legitimate user activity.

## Scope — build this

**Interfaces** — `src/interfaces/lending/`:
- `ILendingVenueAdapter.sol`:
  ```solidity
  struct Call { address target; bytes data; }

  function asset() external view returns (address);          // must equal WSTETH
  function positionToken() external view returns (address);  // aToken / share token
  function supplyCalls(uint256 amount, address holder) external view returns (Call[] memory);
  function withdrawCalls(uint256 amount, address holder) external view returns (Call[] memory);
  function balanceOf(address holder) external view returns (uint256 wsteth);
  ```
- `src/interfaces/morpho/IMorpho.sol` — only what the adapter needs (`supply`, `withdraw`,
  `position`, `MarketParams`, `Id`).

  > **Shared file.** `task-01-morpho-leverage.md` also creates `src/interfaces/morpho/IMorpho.sol`
  > (it needs `borrow` / `repay` / `flashLoan` / `setAuthorization`). If the file already exists,
  > **extend it — do not overwrite it**, and keep both task's methods. Same for any `MockMorpho` in
  > `test/mocks/`: extend rather than replace. These are the only two files the two tasks share.

**Contracts:**
- `src/strategy/LendingRouterStrategy.sol` — implements `IStrategy`, inherits `AllowList`,
  `FeaturePausable`, `StrategyCallForwarderRegistry`.
  - Namespaced storage: `mapping(uint16 => address) adapters`, `mapping(uint16 => bool) venueEnabled`,
    `uint16 defaultVenueId`, per-user active-venue tracking (a `uint256` bitmap is fine and cheap,
    capping at 256 venues), the `ExitRequest` mapping modelled on `AaveStrategy.sol:63-76`, and
    `uint256 minRebalanceInterval` + `mapping(address => uint256) lastKeeperRebalanceAt` for the
    keeper cooldown (constraint 8).
  - Roles: `SUPPLY_PAUSE_ROLE` / `SUPPLY_RESUME_ROLE` as in `AaveStrategy`, plus
    `VENUE_MANAGER_ROLE` (timelock) and `REBALANCE_ROLE` (keeper).
- `src/strategy/adapters/AaveVenueAdapter.sol` — a mechanical extraction of `AaveStrategy`'s existing
  approve/supply and withdraw call sequences (`AaveStrategy.sol:179-188` and `:270-273`).
- `src/strategy/adapters/MorphoVenueAdapter.sol`.
- `src/factories/LendingRouterStrategyFactory.sol` — mirror `src/factories/AaveStrategyFactory.sol`.
  `STRATEGY_ID = keccak256("strategy.lending-router.v1")`;
  `deployBytes = abi.encode(bool allowListEnabled, address[] initialAdapters, uint16 defaultVenueId)`.

**Key signatures:**
```solidity
supply(address referral, uint256 wstethToMint, bytes params) payable returns (uint256 stv);
  // params: abi.encode(uint16 venueId); empty params => defaultVenueId
rebalance(address user, uint16 fromVenue, uint16 toVenue, uint256 amount);
  // if user != _msgSender(), require REBALANCE_ROLE
rebalanceBatch(address[] users, uint16 from, uint16 to);          // REBALANCE_ROLE
requestExitByWsteth(uint256 wsteth, bytes params) returns (bytes32);
  // params: abi.encode(uint16[] drawOrder); default = active-venue order
finalizeRequestExit(bytes32 requestId);                            // bookkeeping, Aave precedent
addVenue(uint16 id, address adapter);                              // VENUE_MANAGER_ROLE
setVenueEnabled(uint16 id, bool enabled);                          // VENUE_MANAGER_ROLE
setMinRebalanceInterval(uint256 seconds);                          // VENUE_MANAGER_ROLE
wstethOf(address user) view returns (uint256);                     // sum across active venues
venueBalanceOf(address user, uint16 venueId) view returns (uint256);
```
`burnWsteth`, `requestWithdrawalFromPool`, `stvOf`, `mintedStethSharesOf` and
`remainingMintingCapacitySharesOf` are near-verbatim copies from `AaveStrategy` — they operate on
pool bookkeeping and are venue-independent.

**Safety post-condition on `rebalance`:** assert the user's total `wstethOf` did not decrease beyond a
configurable tolerance. This guards against both adapter bugs and a compromised keeper.

**Disabling a venue must block new supply into it but must never block exits from it.**

## Suggested order of work

1. Build `AaveVenueAdapter` and the router, and prove the router reproduces `AaveStrategy`'s
   behaviour exactly — run the assertions in `test/integration/aave.test.sol` against the router as a
   regression gate before adding anything else.
2. Venue registry + admin surface + `wstethOf` aggregation.
3. `rebalance` + post-condition.
4. `MorphoVenueAdapter`.

## Tests required

`test/unit/lending-router/` using mocks in `test/mocks/` (there is an existing Aave mock pattern —
see `script/DeployAaveMock.s.sol` and `test/integration/aave-mock.test.sol`). Note `test/unit/aave/`
does **not** exist; Aave is currently integration-tested only. Cover:

- supply to default and to explicit venue; supply into a disabled venue reverts
- multi-venue position: `wstethOf` sums correctly with unequal accrual
- partial exit drawing across two venues
- rebalance accounting; rebalance post-condition trips on a value-losing adapter
- self-rebalance without `REBALANCE_ROLE` succeeds; rebalancing another user without it reverts
- keeper-initiated rebalance of the same user within `minRebalanceInterval` reverts; self-rebalance is
  exempt from the cooldown even if called back-to-back; `setMinRebalanceInterval` is
  `VENUE_MANAGER_ROLE`-gated
- exit from a disabled venue still works
- adapter returning malformed calldata is handled (reverts, does not silently no-op)
- exit request idempotency (`finalizeRequestExit` twice reverts)
- pause/resume gating, and that a freshly-initialized strategy is paused

Also add a forked integration test at `test/integration/lending-router.test.sol` covering two real
venues.

## Acceptance criteria

- `forge build` clean, `forge fmt --check` clean.
- `FOUNDRY_PROFILE=test forge test --match-path 'test/unit/lending-router/*'` all green.
- Contract under 24KB.
- Every `DECIDED:` above is respected.
- The `SUPPLY_RESUME_ROLE` gotcha (constraint 3) is documented in the deploy script.

## Non-goals — do not build these

- Any on-chain rate comparison or automatic venue selection.
- The off-chain keeper itself, or monitoring/alerting.
- Euler / Fluid / Spark adapters.
- Mainnet deploy configs. A Hoodi config + deploy script mirroring the Aave ones is in scope; mainnet
  is not.
- Leverage of any kind (that is a separate task).

## Ask me before proceeding if

- The `Call[]`-returning adapter shape turns out to be materially more expensive in gas than having
  adapters execute directly — flag the measurement and your recommendation before switching.
- Reproducing `AaveStrategy`'s behaviour exactly requires changing `AaveStrategy` or `IStrategy`.
