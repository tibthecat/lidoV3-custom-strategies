# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

A Foundry (Solidity 0.8.30) project implementing a liquid-staking "wrapper" pool system on top of Lido V3
stVaults, with optional stETH minting and external yield strategies (Aave, Mellow, GGV). See
[README.md](README.md) for the user-facing architecture overview and [src/scenarios.md](src/scenarios.md)
for detailed accounting/withdrawal scenario notes — read both before making non-trivial changes to
`StvPool`/`StvStETHPool`/`WithdrawalQueue`.

## Prerequisites

Required on PATH before anything below works: **Foundry** (`forge`/`cast`/`anvil`, current release —
`foundryup`), **`just`** ≥ 1.43.1 (the version CI pins), **`git`** (deps are submodules — a fresh clone
needs `git submodule update --init --recursive`), **`bash`** + **`jq`** + GNU `date`/`sed` (several
recipes are bash scripts that shell out to these). **Node.js with `corepack`/`yarn`** is needed *only* for
`just core-init` / `just core-deploy` (cloning and deploying a local Lido core). `solc` 0.8.30 is pinned in
`foundry.toml` and fetched automatically by `forge`.

**On Windows, run everything under WSL2** with a WSL-local `foundryup` install. The `just` recipes assume a
POSIX shell, and a stale Windows-global Foundry mis-executes forked Pectra state and produces spurious
integration-test reverts (`NotActivated`, empty-data reverts on Lido's Aragon proxies) that look like real
failures but aren't. See [README.md](README.md#prerequisites).

### Invoking WSL from a Windows shell (agents, CI-on-Windows, IDE tasks)

`forge` is **not** on the Windows `PATH` — it lives inside WSL at `~/.foundry/bin`. `foundryup` adds that
directory in `~/.bashrc`, which only *interactive* shells source, so `wsl bash -c '…'` and `wsl bash -lc '…'`
both come up empty and make Foundry look uninstalled. Export the path explicitly instead:

```bash
wsl -e bash -c 'export PATH=$HOME/.foundry/bin:$PATH; cd /mnt/e/path/to/repo; just test-unit'
```

Three gotchas when driving this from PowerShell:

- The repo lives on a Windows drive, so the WSL path is `/mnt/<drive-letter>/…` with a lowercase letter
  (`E:\dev\…` → `/mnt/e/dev/…`).
- `just` may resolve to a different binary in login vs. interactive shells (`~/.local/bin/just` vs
  `/usr/bin/just`); adding `$HOME/.local/bin` to `PATH` alongside `.foundry/bin` keeps it deterministic.
- Prefix the command with `set -f` whenever an argument contains a glob. Bash expands
  `--match-path test/unit/aave-leverage/*` into a list of files before `forge` ever sees it, and `forge`
  then rejects the extra arguments. Quoting is unreliable here because the outer shell strips a layer.

## Commands

Build:
```bash
forge build
```

Format (CI checks this with `forge fmt --check`):
```bash
forge fmt
```

Unit tests (no env vars needed, runs everything except `test/integration/*`):
```bash
just test-unit
```

Integration tests (require `RPC_URL`, `CORE_LOCATOR_ADDRESS`, `DEPLOYER`, `PRIVATE_KEY` via an `.env.*` file):
```bash
just -E .env.hoodi.local test-integration                       # all integration tests
just -E .env.hoodi.local test-integration "stv-pool.test.sol"    # single file, matched against test/integration/**
```

To run a single unit test file or test function directly with forge (bypassing `just`), use the `test`
profile so the compiled artifacts match the ones `just test-unit` produces:
```bash
FOUNDRY_PROFILE=test forge test --match-path 'test/unit/aave/*' -vvv
FOUNDRY_PROFILE=test forge test --match-test testSupplyMintsWsteth -vvv
```

Deployment is a two-phase `just` workflow (factory → pool start → pool finish); see
[README.md](README.md#deployment) for the full sequence and required config JSON shape
(`config/*.json`). Local dev against a fresh Lido core uses `just core-init` + `just core-deploy` +
`anvil --chain-id 1 --auto-impersonate`.

## Architecture

### Component graph

Each deployed pool instance wires together: **Vault** (Lido V3 `StakingVault`, holds validators) →
**Dashboard** (Lido V3 role/operations gateway to the vault, e.g. `fund`, `mint`, `burn`, `rebalance`) →
**Pool** (ERC20, user-facing, transfer-restricted "stv" share token) → **WithdrawalQueue** (async unstaking) →
**Distributor** (node-operator fee distribution) → **Timelock** (admin of everything, with an execution
delay). An optional **Strategy** sits alongside the Pool for external yield.

`src/Factory.sol` is the entry point that deploys and wires all of this. It delegates the actual
contract deployment to per-component sub-factories in `src/factories/` (kept separate specifically to
keep `Factory` itself under the 24KB bytecode limit).

### Pool types (one contract inheritance chain, not runtime branching)

| Type | File | Minting | Strategy | Allowlist |
|------|------|---------|----------|-----------|
| StvPool | `src/StvPool.sol` | no | no | optional |
| StvStETHPool | `src/StvStETHPool.sol` (extends StvPool) | yes | no | optional |
| StvStrategyPool | uses `StvStETHPool` + a `Strategy` contract | yes | yes | required |

`StvPool` implements everything common: ERC20 accounting (assets/shares math modeled on ERC4626, but with
27-decimal "stv" shares vs 18-decimal ETH/stETH assets), `AccessControlEnumerable`-based roles, `AllowList`
gating, and vault-disconnection/liability bookkeeping. `Factory.derivePoolType()` picks which
implementation to deploy based on `mintingEnabled` / `strategyFactory != address(0)` in the config —
there's no single pool contract that branches on a type enum.

**stv is transferable, subject to three guards** — `transfer`/`transferFrom`/`approve` are stock
OpenZeppelin, and only `_update` is overridden. `StvPool._update` applies two pool-wide freezes
(`_checkNoBadDebt`, `_checkNoUnassignedLiability`); `StvStETHPool._update` additionally requires the
*sender* to retain enough stv to back their own minted stETH shares (a sender with
`mintedStethSharesOf == 0` is unrestricted). Notably the `AllowList` does **not** gate transfers —
`_checkAllowList` guards only `_deposit` — so stv can reach a non-allowlisted address even on a strategy
pool. See `test/unit/stv-pool/Transfers.test.sol` and `test/unit/stv-steth-pool/TransferBlocking.test.sol`
for the authoritative behavior; don't describe stv as non-transferable.

### Two-phase deployment (start / finish)

Every `Factory` deployment function is split into `*Start` and `createPoolFinish` because of circular
dependencies (Pool needs the WithdrawalQueue address and vice versa; Strategy needs the Pool address).
**Start** deploys proxies pointed at a `DummyImplementation` placeholder, deploys the Vault+Dashboard
*without* connecting to VaultHub, and records a commitment hash of all the config with a 24h deadline
(`DEPLOY_START_FINISH_SPAN_SECONDS`). **Finish** (payable, requires `VAULT_HUB.CONNECT_DEPOSIT()` ETH)
re-validates that same hash, connects the vault to VaultHub, upgrades the proxies to their real
implementations via `OssifiableProxy.proxy__upgradeToAndCall`, deploys the strategy if configured, grants
all operational roles (see README's Role Architecture table), and finally hands `DEFAULT_ADMIN_ROLE` on
Pool/Dashboard to the Timelock. Both calls must come from the same `msg.sender` and pass byte-identical
config structs — mismatches cause the hash lookup to fail with `InvalidConfiguration`.

### Strategy pattern (`src/strategy/`, `src/interfaces/IStrategy.sol`)

Strategies (`AaveStrategy`, `AaveLeverageStrategy`, `MellowStrategy`, `GGVStrategy`) implement `IStrategy`
and are deployed via an `IStrategyFactory` passed into `Factory.createPoolStart`. Each strategy inherits
`StrategyCallForwarderRegistry` (`src/strategy/StrategyCallForwarderRegistry.sol`), which lazily deploys a
per-user `StrategyCallForwarder` proxy (`src/strategy/StrategyCallForwarder.sol`) — a minimal
`Ownable`+`ReentrancyGuard` contract whose only job is `doCall`/`doCallWithValue`/`sendValue` on behalf of
its owner (the strategy). This exists so each user's strategy position (aTokens, Mellow shares, etc.) is
held in an isolated per-user contract instead of commingled in the strategy contract itself, and so the
strategy can route pool-level calls (`depositETH`, `mintWsteth`, `requestWithdrawal`, ...) *as if* the user
called them directly. When adding a new strategy, follow this same shape: constructor takes `strategyId_`
+ `strategyCallForwarderImpl_` for `StrategyCallForwarderRegistry`, plus `AllowList`/`FeaturePausable` for
admin controls, and `initialize(admin, pauser)` is called once by `Factory` through an `OssifiableProxy`
(never call it directly). See `src/strategy/AaveStrategy.sol` for a fully-commented reference
implementation, including the design-decision comments explaining synchronous-vs-async exit handling
(Aave is sync; Mellow/GGV are async via redeem queues) — match that reasoning rather than re-deriving it
when writing a new strategy's `requestExitByWsteth`/`finalizeRequestExit`.

`AaveLeverageStrategy` extends that shape with a flash-loan leveraged loop: `supply`'s `params` optionally
carry `(flashBorrowWeth, wstethToMint)` to build leverage, and `requestExitByWsteth`'s `_params` carry
`(flashBorrowWethForRepay, wstethToSwapForRepay, minWethOutFromSwap)` to unwind it. The build leg mints
natively through the pool (`depositETH` + `mintWsteth`); only the unwind leg swaps, via a pluggable
`ISwapAdapter`, because Lido unstaking cannot settle inside one transaction. It borrows on the forwarder's
behalf through Aave credit delegation (granted lazily on first leveraged supply) and gates every
leverage-changing call on a post-hoc `MIN_HEALTH_FACTOR_WAD` check — read the contract-level NatSpec before
changing any of it.

### Proxies

`src/proxy/OssifiableProxy.sol` is the upgradeable proxy used everywhere (pool, withdrawal queue, strategy).
`src/proxy/DummyImplementation.sol` is the throwaway placeholder implementation proxies point at between
`*Start` and `*Finish`, purely to give the proxy *some* valid implementation before initialization.

### Roles

Roles are granted directly in `Factory.createPoolFinish` (not baked into constructors) — see the Role
Architecture table in [README.md](README.md#role-architecture) for the full Pool/Dashboard/Distributor role
map (Timelock = admin everywhere, Emergency Committee = pause roles, Pool = FUND/REBALANCE/MINT/BURN on
Dashboard, WithdrawalQueue = WITHDRAW on Dashboard).

## Test layout

- `test/unit/` — no external env needed, organized by component (`stv-pool/`, `stv-steth-pool/`,
  `withdrawal-queue/`, `allow-list/`, `aave/`, `aave-leverage/`, `mellow/`, `ggv/`, `distributor/`). Run
  via `just test-unit`.
- `test/integration/` — forked-chain tests requiring `RPC_URL`/`CORE_LOCATOR_ADDRESS`, one file per
  end-to-end flow (factory deployment, dashboard roles, disconnect, timelock upgrade, etc).
- `test/mocks/` — mocks for Lido core contracts (`MockDashboard`, `MockVaultHub`, `MockStakingVault`,
  `MockWETH`, ...) used by unit tests instead of a forked chain.
- `test/utils/` — shared test harnesses, notably `CoreHarness.sol` (spins up a mock Lido core) and
  `*PoolHarness.sol` (per-pool-type test scaffolding).
- `test/solvency/` — invariant/solvency-style tests (currently Mellow).

The two Aave strategies are covered at both levels. Unit tests build on a shared per-directory harness —
`test/unit/aave/SetupAaveStrategy.sol` (MockDashboard-backed `StvStETHPool` + `MockAavePool`) and
`test/unit/aave-leverage/SetupAaveLeverageStrategy.sol` (adds `MockAaveLeveragePool`, `MockWETH`,
`MockVariableDebtToken` and `MockSwapAdapter`, with WETH liquidity seeded into both the Aave mock and the
swap adapter so flash loans and unwind swaps actually settle). Add new cases by extending those setups
rather than re-wiring mocks per file. On top of that, `test/integration/aave-mock.test.sol` runs the same
flows on any fork with a real Lido core, and `test/integration/aave.test.sol` runs them against the real
Aave v3 market on a mainnet fork.

One Foundry footgun bites repeatedly in these tests: `vm.prank` is consumed by the *next* external call,
so reading a role constant or a view (`strategy.SUPPLY_PAUSE_ROLE()`, `_mintableFor(...)`) inline in a
pranked statement's arguments silently spends the prank, and the call under test runs as the test contract.
The same applies to `vm.expectRevert`. Hoist such reads into a local before pranking.

`foundry.toml`'s `[profile.lint]` excludes `mixed-case-variable`/`mixed-case-function`/`pascal-case-struct`
lints — this codebase intentionally uses `SCREAMING_CASE` for immutables/constants (e.g. `POOL`, `WSTETH`,
`AAVE_POOL`) rather than forge's default mixedCase convention; don't "fix" that.

## Documentation resources

For background on the underlying Lido V3 primitives this repo builds on (stVaults, `StakingVault`,
`Dashboard`, `VaultHub`, oracle reports, disconnection/rebalance mechanics), prefer the local snapshots
below over general knowledge — they're pinned copies of the real Lido docs and won't drift:

- [docs/lido-v3-whitepaper.md](docs/lido-v3-whitepaper.md) — Lido V3 Technical Paper (stVaults design,
  minting, executive summary of the December 2025 release).
- [docs/llms-full.txt](docs/llms-full.txt) — full concatenated Lido documentation dump (protocol contracts,
  stVaults, node operator/vault manager/oracle guides, CSM, Earn) mirrored from docs.lido.fi; large, so grep
  for the relevant section header rather than reading it whole.

If those don't cover something, the live sources they're mirrored from are:

- [lido.fi/how-lido-works](https://lido.fi/how-lido-works) — high-level protocol overview.
- [docs.lido.fi](https://docs.lido.fi/) — canonical Lido developer documentation (source for `llms-full.txt`).
- [docs.lido.fi/lido-v3-whitepaper](https://docs.lido.fi/lido-v3-whitepaper) — source for the whitepaper above.

For Aave (used by `AaveStrategy`/`AaveLeverageStrategy`), the [Aave V3 docs](https://docs.aave.com/) cover
the pool/aToken/debt-token/liquidation mechanics assumed by `src/strategy/AaveStrategy.sol` and
`src/strategy/AaveLeverageStrategy.sol`.
