# Vaults Wrapper

Liquid staking pool system built on Lido V3 vaults with support for minting and external yield strategies.

## Prerequisites

| Tool | Version | Needed for |
|------|---------|------------|
| [Foundry](https://book.getfoundry.sh/getting-started/installation) (`forge`, `cast`, `anvil`) | current release — run `foundryup` | everything (build, test, deploy) |
| [`just`](https://github.com/casey/just#installation) | ≥ 1.43.1 (version CI pins) | all `just` recipes |
| `git` | any recent | dependencies are git submodules |
| `bash` | any recent | several `just` recipes are `#!/usr/bin/env bash` scripts |
| [`jq`](https://jqlang.github.io/jq/) | any recent | `deploy-all`, `verify-all`, reading `deployments/*.json` |
| GNU coreutils (`date`, `sed`) | any recent | timestamped filenames in `deploy-all` |
| [Node.js](https://nodejs.org/) with `corepack` (ships with Node ≥ 16.9) + `yarn` | any recent LTS | **only** `just core-init` / `just core-deploy` (local Lido core) |

Notes:

- **Windows: use WSL2.** The `just` recipes assume a POSIX shell plus `bash`/`jq`/`date`/`sed`, and a stale
  Windows-global Foundry is a known source of spurious fork-test failures (see
  [Testing](#testing)). Run the whole workflow inside WSL with its own `foundryup`-installed Foundry.
  Driving WSL from a Windows shell needs `export PATH=$HOME/.foundry/bin:$PATH` first — `foundryup` puts
  that on the path via `~/.bashrc`, which non-interactive shells never read, so `forge` otherwise looks
  uninstalled. See [CLAUDE.md](CLAUDE.md#invoking-wsl-from-a-windows-shell-agents-ci-on-windows-ide-tasks).
- Foundry's `solc` 0.8.30 (pinned in `foundry.toml`) is downloaded automatically on first build — no
  separate install.
- `just` itself needs no Rust unless you install it via `cargo install just@1.43.1` (what CI does); the
  prebuilt binaries and OS packages work fine.
- `ETHERSCAN_API_KEY` is only required when `PUBLISH_SOURCES` is set (source verification on live
  networks).

### First-time setup

```bash
git clone --recurse-submodules <repo-url>
cd lidoV3-custom-strategies
# already cloned without submodules:
git submodule update --init --recursive

foundryup          # install / update Foundry
forge build        # downloads solc 0.8.30, compiles
just test-unit     # sanity check, needs no env vars

cp .env.example .env.hoodi.local   # then fill in RPC_URL / CORE_LOCATOR_ADDRESS / DEPLOYER / PRIVATE_KEY
```

## Quick Start

```bash
# Build
forge build

# Run tests
just test-unit                              # Unit tests (no env needed)
just -E .env.hoodi.local test-integration   # Integration tests (requires env)

# Format code
forge fmt
```

**Note:** Integration tests and deployment scripts require environment variables. Use `.env.*` files with `just -E`:
```bash
just -E .env.hoodi.local <command>    # Hoodi testnet
just -E .env.local <command>          # Local development
```

## Architecture

The system consists of:
- **Pool** (ERC20) - User-facing liquid staking token
- **Vault** - Lido V3 staking vault with validators
- **Dashboard** - Vault role management and operations interface
- **Withdrawal Queue** - Handles unstaking requests
- **Distributor** - Fee distribution to node operators
- **Timelock** - Admin for all components with execution delay
- **Strategy** (optional) - External yield optimization

## Pool Types

| Type | Minting | Strategy | Allowlist | Use Case |
|------|---------|----------|-----------|----------|
| **StvPool** | ❌ | ❌ | Optional | Basic staking pool |
| **StvStETHPool** | ✅ | ❌ | Optional | Pool with stETH liquidity management |
| **StvStrategyPool** | ✅ | ✅ | Required | Pool with external strategy (e.g., GGV) |

- **Minting**: Pool can mint/burn stETH for advanced liquidity operations
- **Strategy**: Pool integrates with external yield optimizer
- **Allowlist**: Restricts deposits to approved addresses

## Deployment

### Two-Phase Process

All deployments use a two-phase pattern for security:

1. **Start** - Deploys components, emits `PoolCreationStarted` with cryptographic commitment
2. **Finish** - Initializes contracts, wires roles, validates integrity (must complete within 24h)

### Using Just

```bash
# Deploy factory (one-time)
just -E .env.hoodi.local deploy-factory

# Deploy all pool types
just deploy-all .env.hoodi.local

# Deploy single pool (two-phase)
just deploy-pool-start $FACTORY_ADDRESS config/hoodi-stv.json
just deploy-pool-finish $FACTORY_ADDRESS deployments/intermediate-<timestamp>.json

# Deploy Mellow strategy factory + Mellow strategy pool on local Hoodi fork
just -E .env.hoodi.local deploy-mellow-strategy-factory
just -E .env.hoodi.local deploy-mellow-pool $FACTORY_ADDRESS config/hoodi-mellow.json
```

### Configuration

Each pool type requires a JSON config. See `config/` directory for examples.

**Required fields:**
- `vaultConfig` - Node operator, manager, fees, confirmation expiry
- `timelockConfig` - Minimum delay, proposer, executor addresses
- `commonPoolConfig` - Token name/symbol, withdrawal delay, emergency committee
- `auxiliaryPoolConfig` - Minting, allowlist, reserve ratio gap settings
- `strategyFactory` - Address of strategy factory (or zero address)
- `mellow` - For Mellow strategy pools only: `vault`, `syncDepositQueue`, `asyncDepositQueue`, `asyncRedeemQueue`

### Factory Contract

**Constructor:**
```solidity
new Factory(locatorAddress, SubFactories({
    stvPoolFactory,
    stvStETHPoolFactory,
    withdrawalQueueFactory,
    distributorFactory,
    timelockFactory
}))
```

**Deployment Functions:**
```solidity
// Simplified wrappers
createPoolStvStart(vaultConfig, timelockConfig, commonPoolConfig, allowlistEnabled)
createPoolStvStETHStart(vaultConfig, timelockConfig, commonPoolConfig, allowlistEnabled, reserveRatioGapBP)

// Generic (used by wrappers above)
createPoolStart(vaultConfig, timelockConfig, commonPoolConfig, auxiliaryConfig, strategyFactory, strategyDeployBytes)

// Finalization (for all pool types)
createPoolFinish(vaultConfig, timelockConfig, commonPoolConfig, auxiliaryConfig, strategyFactory, strategyDeployBytes, intermediate)
```

### Start Phase Deploys

1. Timelock controller
2. Pool proxy (uninitialized with DummyImplementation)
3. Withdrawal queue proxy (uninitialized)
4. Vault + Dashboard (not connected to VaultHub yet)
5. Withdrawal queue implementation
6. Distributor
7. Pool implementation (StvPool or StvStETHPool based on config)
8. Stores deployment hash with 24h deadline

### Finish Phase Actions

1. Validates deployment hash, deadline, and sender
2. Connects vault to VaultHub (requires ETH = `VAULT_HUB.CONNECT_DEPOSIT()`)
3. Upgrades pool proxy to real implementation and initializes
4. Upgrades withdrawal queue proxy and initializes
5. Deploys strategy (if specified) and adds to allowlist
6. Grants emergency committee roles (pause deposits/minting)
7. Grants operational roles (fund, rebalance, withdraw, mint, burn)
8. Transfers admin to timelock
9. Emits `PoolCreated` event

### Role Architecture

**Pool:**
- `DEFAULT_ADMIN_ROLE` → Timelock
- `DEPOSITS_PAUSE_ROLE` → Emergency Committee
- `MINTING_PAUSE_ROLE` → Emergency Committee (if minting enabled)

**Dashboard:**
- `DEFAULT_ADMIN_ROLE` → Timelock
- `FUND_ROLE` → Pool
- `REBALANCE_ROLE` → Pool
- `WITHDRAW_ROLE` → Withdrawal Queue
- `MINT_ROLE`, `BURN_ROLE` → Pool (if minting enabled)
- `PAUSE_BEACON_CHAIN_DEPOSITS_ROLE` → Emergency Committee

**Distributor:**
- `MANAGER_ROLE` → Node Operator Manager

### Gas Optimization Notes

- Circular dependencies (Pool ↔ Withdrawal Queue, Pool ↔ Strategy) resolved by deploying proxies first with DummyImplementation, then upgrading
- All cross-contract references stored as `immutable` to save gas on operations
- Separate factories keep main Factory under 24KB bytecode limit

## Local Development

### Setup Lido Core

```bash
# Clone and install dependencies
just core-init feat/vaults

# Deploy to local Anvil
just core-deploy lido-core 9123
```

### Deploy Pool System

```bash
# Start local node
anvil --chain-id 1 --auto-impersonate --port 9123

# In another terminal
export CORE_LOCATOR_ADDRESS=$(jq -r '.lidoLocator.proxy.address' lido-core/deployed-local.json)
export RPC_URL=http://localhost:9123

# Deploy factory
just deploy-factory

# Deploy pools
just deploy-all .env.local
```

### Testing

```bash
# Unit tests (no env required)
just test-unit

# Integration tests (requires env with RPC_URL and CORE_LOCATOR_ADDRESS)
just -E .env.hoodi.local test-integration

# Specific test file
just -E .env.hoodi.local test-integration "stv-pool.test.sol"
```

**Required environment variables:**
- `RPC_URL` - RPC endpoint with deployed Lido core
- `CORE_LOCATOR_ADDRESS` - Address of Lido Locator contract
- `DEPLOYER` - Deployer address (for deployments)
- `PRIVATE_KEY` - Private key (for deployments)

> **Fork tests require a modern Foundry.** Integration tests fork a live network (e.g. Hoodi,
> which runs Pectra). An outdated `forge`/`anvil` mis-executes that state and produces
> spurious reverts (`NotActivated`, empty-data reverts on Lido's Aragon proxies) that are not real
> chain conditions. Use a current Foundry (`foundryup`); CI already does. On Windows, a stale
> global toolchain is a common culprit — run under WSL with an up-to-date Foundry instead.

#### Testing the Aave strategies

Both Aave strategies have unit coverage that needs no RPC at all, run as part of `just test-unit`:

```bash
FOUNDRY_PROFILE=test forge test --match-path 'test/unit/aave/*' -vvv           # AaveStrategy
FOUNDRY_PROFILE=test forge test --match-path 'test/unit/aave-leverage/*' -vvv  # AaveLeverageStrategy
```

These run against `MockDashboard` plus the Aave mocks in `src/mock/aave/`, and cover constructor and
factory wiring, supply/pause/allowlist gating, the exit request/finalize lifecycle, and — for the
leverage strategy — flash-loan leverage build and unwind, the health-factor floor, flash-loan callback
authorization, and the reentrancy guard.

#### Running the Aave strategy against a Hoodi fork

`test/integration/aave-mock.test.sol` exercises `AaveStrategy` against a mock Aave pool (no real
Aave deployment exists on Hoodi), so it runs on any fork given only a Lido locator. Two ways:

```bash
# Via just (matches CI; needs an env file with a real Hoodi RPC_URL + CORE_LOCATOR_ADDRESS)
just -E .env.hoodi test-integration "aave-mock.test.sol"

# Or a self-contained forge command (no env file needed)
CORE_LOCATOR_ADDRESS=0xe2EF9536DAAAEBFf5b1c130957AB3E80056b06D8 \
  forge test --match-path 'test/integration/aave-mock.test.sol' \
  --fork-url https://hoodi.drpc.org -vv
```

Prefer `just` for the normal, env-configured workflow; use the plain `forge` command for a quick
ad-hoc run. (`test/integration/aave.test.sol` is the mainnet counterpart — it needs the *real* Aave
v3 pool and only runs against a mainnet fork.)

## Output Artifacts

- `deployments/pool-factory-latest.json` - Factory and sub-factory addresses
- `deployments/intermediate-<timestamp>-<config>.json` - Intermediate state for finish phase
- `deployments/pool-instance-<config>-<chainId>-<timestamp>.json` - Final deployment with all addresses

## Available Commands

```bash
just --list                              # Show all available commands

# Deployment (requires -E .env.xxx)
just -E .env.xxx deploy-factory          # Deploy factory
just -E .env.xxx deploy-pool-start ...   # Start pool deployment
just -E .env.xxx deploy-pool-finish ...  # Finish pool deployment  
just -E .env.xxx deploy-all <env>        # Deploy factory + all pool types
just -E .env.xxx deploy-mellow-strategy-factory
just -E .env.xxx deploy-mellow-pool ...

# Testing
just test-unit                           # Run unit tests (no env needed)
just -E .env.xxx test-integration [path] # Run integration tests (requires env)

# Local core setup
just core-init [branch]                  # Clone and setup Lido core
just core-deploy [subdir] [port]         # Deploy Lido core locally
```

## Documentation

- [Foundry Book](https://book.getfoundry.sh/)
- [Lido V3 Vaults](https://github.com/lidofinance/core)
