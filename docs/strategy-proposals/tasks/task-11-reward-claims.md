# Task: `RewardClaimable` — let per-user forwarders claim external incentives

Add a shared, opt-in mechanism for claiming venue incentives that accrue to a user's
`StrategyCallForwarder` and are **not** part of the position's wstETH balance: Merkl campaigns (live
for wstETH today), EigenLayer's EIGEN incentives, curator/venue reward programmes.

Today nobody can claim them. The forwarder only obeys its owner (the strategy), and no strategy has a
claim path — so these tokens either sit unclaimed forever or, worse, we quote gross APR that includes
rewards no user can actually collect. This is small, unglamorous, and it is the difference between
quoting yield honestly and not.

Read `CLAUDE.md` first (it loads automatically). Background research:
`docs/strategy-proposals/07-next-wave.md` §C4.

## The security crux — read this before designing anything

The forwarder is the user's entire position. A claim path is, structurally, "let someone make an
arbitrary call from the forwarder", which is exactly the thing the forwarder's narrow interface exists
to prevent. **The whole task is making that safe.** Two independent controls, both required:

1. **An admin allowlist of `(target, selector)` pairs**, not just targets. A reward distributor
   contract may expose more than a claim function.
2. **A post-condition**: `wstethOf(user)` must not decrease, and the position token / pool / wstETH /
   stETH / the pool's stv token must never be permitted targets — reject them at allowlist-add time,
   not just at call time.

If you cannot satisfy both, stop and ask rather than shipping one of them.

## Decisions already made — do not re-litigate

- `DECIDED:` **Ship it as an abstract mixin, `src/strategy/RewardClaimable.sol`**, inherited opt-in by
  individual strategies — the same shape `StrategyCallForwarderRegistry` and `FeaturePausable` already
  use. Do **not** widen `IStrategy`; the repo's precedent (`ICompositeChild`) is that optional
  capability goes in its own interface that strategies opt into.
- `DECIDED:` **Wire it into `LendingRouterStrategy` only, in this task.** It is the strategy with the
  most reward-bearing venues and it is where `task-09`'s new venues land. Other strategies can inherit
  it later; retro-fitting deployed strategies means proxy upgrades and is a separate decision.
- `DECIDED:` **Claim, then sweep to the user's own address.** The distributor pays the forwarder (it is
  the address that holds the position and appears in the Merkl tree), so the flow is
  `doCall(distributor, claimCalldata)` then `safeTransferERC20(token, user, balance)` — both already
  on the forwarder, no new forwarder capability.
- `DECIDED:` **No swapping, no auto-compounding, no conversion to wstETH.** Rewards leave as whatever
  token they are. Converting would need a swap venue and price bounds, i.e. an oracle-shaped
  dependency, for a feature whose entire value is that it is cheap. Compounding is a separate proposal
  if anyone wants it.
- `DECIDED:` **Anyone may trigger a claim for any user; proceeds always go to that user.** No role
  needed. There is no griefing vector worth a role here — the caller pays gas and the user receives
  the tokens — and permissionless claiming is what lets an operator batch-claim on users' behalf.
- `DECIDED:` **Merkle proofs and claim calldata come from off-chain, passed in by the caller.** The
  contract validates the `(target, selector)` pair and the post-condition; it does not construct or
  verify proofs. Do not put a Merkle verifier in Solidity.

## Repo conventions you must follow

- Solidity 0.8.30, Foundry. Run `forge fmt` before finishing — CI runs `forge fmt --check`.
- Unit tests: `FOUNDRY_PROFILE=test forge test --match-path 'test/unit/reward-claims/*' -vvv`
- `SCREAMING_CASE` immutables/constants are intentional. Do not "fix" them.
- On Windows, run everything under WSL2.

## Architectural constraints — these cause real bugs if missed

1. **Use ERC-7201 namespaced storage** for the allowlist — follow
   `src/strategy/AaveLeverageStrategy.sol:139`. The mixin is inherited into proxied strategies, so a
   plain storage slot would collide. This is the single highest-risk detail in the task.
2. The forwarder is `Ownable` + `ReentrancyGuard`, exposing only `doCall` / `doCallWithValue` /
   `sendValue` / `safeTransferERC20`. Work within that; **do not add capabilities to the forwarder.**
3. Forwarder addresses are `CREATE2`-deterministic (`chainid, STRATEGY_ID, strategy, user`) and may
   not be deployed yet. Claiming for a user with no forwarder must revert cleanly, not deploy one as a
   side effect — check the registry's existing lazy-deploy semantics and match whatever `wstethOf`
   does for an unknown user.
4. Rewards are ERC-20. If a campaign pays an NFT or 1155, the forwarder cannot receive it (no
   `onERC721Received` / `onERC1155Received`) — out of scope, and worth a NatSpec note.
5. Watch the 24KB limit — this mixin adds bytecode to every strategy that inherits it, and
   `LendingRouterStrategy` is already the largest strategy in the repo. Measure before and after; if
   it does not fit, say so rather than trimming the safety checks.

## Scope — build this

**`src/strategy/RewardClaimable.sol`** (abstract):

```solidity
bytes32 public constant REWARD_MANAGER_ROLE = keccak256("REWARD_MANAGER_ROLE");

// admin surface (REWARD_MANAGER_ROLE, i.e. timelock)
allowClaimTarget(address target, bytes4 selector, bool allowed);
setRewardTokenAllowed(address token, bool allowed);

// permissionless
claimRewards(address user, Call[] calldata calls, address[] calldata tokensToSweep);
claimRewardsBatch(address[] calldata users, Call[][] calldata calls, address[][] calldata tokensToSweep);

// views
isClaimTargetAllowed(address target, bytes4 selector) view returns (bool);
isRewardTokenAllowed(address token) view returns (bool);
```

Behaviour:
- every entry in `calls` must have its `(target, selector)` allowlisted — decode the selector from the
  first 4 bytes and reject calldata shorter than 4 bytes;
- `allowClaimTarget` must **revert** if `target` is the pool, wstETH, stETH, the stv token, or any
  registered venue position token — enumerate what you can and document what you cannot;
- every token in `tokensToSweep` must be allowlisted, and must not be any of the above;
- after the calls, sweep each token's full forwarder balance to `user` via `safeTransferERC20`;
- assert `wstethOf(user)` did not decrease across the whole operation (declare it `virtual` in the
  mixin; the inheriting strategy already implements `wstethOf`);
- emit one event per claim with `(user, caller, token, amount)`.

**Wire into `LendingRouterStrategy`**: inherit the mixin, grant `REWARD_MANAGER_ROLE` to the timelock
in the factory/deploy path alongside the existing roles, and document in the deploy README that the
allowlist starts **empty** — no target is claimable until the timelock adds it. That is the intended
default.

## Tests required

`test/unit/reward-claims/` with a `MockRewardDistributor` (pays an ERC-20 on a claim call) and a
`MockMaliciousDistributor` (tries to move the position). Cover:

- happy path: claim + sweep, tokens land at the **user**, not the forwarder and not the strategy
- an un-allowlisted `(target, selector)` reverts; an allowlisted target with a *different* selector
  reverts
- a non-allowlisted sweep token reverts
- `allowClaimTarget` reverts for the pool / wstETH / stETH / stv / a venue position token
- a distributor that withdraws from the venue trips the `wstethOf` post-condition and reverts
- calldata shorter than 4 bytes reverts
- claiming for a user with no deployed forwarder reverts cleanly and deploys nothing
- batch claim over several users; one failing user does not silently skip the rest (decide and test
  the semantics explicitly — all-or-nothing is fine, and simpler)
- roles: `allowClaimTarget` / `setRewardTokenAllowed` are `REWARD_MANAGER_ROLE`-gated
- storage: an upgrade-layout test proving the ERC-7201 namespace does not collide with
  `LendingRouterStrategy`'s own namespace

**Foundry footgun:** `vm.prank` / `vm.expectRevert` are consumed by the *next* external call, so
reading `REWARD_MANAGER_ROLE` inline in a pranked statement's arguments silently spends the prank.
Hoist into a local.

## Acceptance criteria

- `forge build` clean, `forge fmt --check` clean.
- `FOUNDRY_PROFILE=test forge test --match-path 'test/unit/reward-claims/*'` all green, and the
  pre-existing `test/unit/lending-router/*` suite still green.
- `LendingRouterStrategy` still under 24KB after inheriting the mixin — report the before/after size.
- Both security controls (allowlist *and* post-condition) present.
- Deploy README states the allowlist ships empty and lists the timelock calls to populate it.

## Non-goals — do not build these

- Swapping, auto-compounding, or converting rewards to wstETH.
- On-chain Merkle proof verification.
- Retro-fitting the mixin onto `AaveStrategy`, `MellowStrategy`, `GGVStrategy`, the leverage
  strategies, or `SymbioticStrategy`.
- Any change to `StrategyCallForwarder` or `IStrategy`.
- An off-chain claim keeper, campaign discovery, or reward accounting/reporting.
- NFT or ERC-1155 rewards.

## Ask me before proceeding if

- The mixin cannot be added to `LendingRouterStrategy` within the 24KB limit.
- The `wstethOf` post-condition cannot be enforced without making the mixin non-abstract or reordering
  inheritance in a way that changes an existing strategy's storage layout.
- A real Merkl claim for a *contract* recipient needs something beyond a plain call from the forwarder
  (e.g. an operator/delegate registration, or a signature from the recipient).
