# 05 — Symbiotic Collateral / Restaking (`SymbioticStrategy`)

**Congruent:** yes · **Exit:** epoch-bounded async · **Oracle:** none · **Risk:** medium-high ·
**Effort:** M (1–3 wks)

> **Revised.** The first draft framed this purely as *restaking* — deposit wstETH, secure networks,
> earn network rewards, and treat that as a yield source uncorrelated with lending. That framing is
> now partly out of date. **Symbiotic launched Core V2 on 1 July 2026** (about five weeks before this
> review) and repositioned from restaking to **collateral markets**, targeting insurance, credit and
> tokenized assets — and, critically, **routing idle vault capital into lending venues such as Aave
> and Morpho** to earn base yield when it isn't actively needed as collateral, which they claim
> gives ~70% greater capital efficiency. Two consequences: the yield is now *hybrid* rather than
> purely network rewards, so the diversification argument against [02](02-lending-router.md) is
> weaker than I originally claimed; and there is now a real V1-vs-V2 decision that did not exist
> when the first draft was written. Both are addressed below.

---

## Description

Deposit the user's minted wstETH into a curated **Symbiotic** vault, where it serves as collateral
backing networks (V1) or a broader set of collateral markets (V2), earning a collateral premium plus
— under V2 — base lending yield on capital that isn't currently committed. Exit is a two-step
withdraw-then-claim bounded by Symbiotic's epoch clock.

The reason this remains the most interesting untapped venue: **wstETH is 64.3% of all collateral
restaked on Symbiotic** — it is already the protocol's dominant asset, so there is no bootstrapping
problem and no thin-market caveat. Symbiotic's architecture separates Vaults (collateral
management), Networks (the services secured), and Operators (who validate), with networks
controlling their own slashing logic, collateral requirements, and reward distribution.

Product-wise this is still the most *thematically aligned* strategy in the set: a Lido V3 stVault is
already a node-operator-run staking product, and collateral provision is the natural adjacency for
that customer base. It's a stronger story than "we also lend on Aave."

Flow: supply ETH → stv → mint wstETH → `vault.deposit(onBehalf = forwarder, amount)`, with the
vault's active shares accruing to the forwarder. Exit: `withdraw(claimer, amount)` queues for the
*next* epoch, then `claim(recipient, epoch)` once that epoch elapses.

## V1 or V2 — the decision this proposal now turns on

| | **Core V1 (restaking vaults)** | **Core V2 (collateral markets)** |
|---|---|---|
| Maturity | Years in production; wstETH-dominant | Mainnet since 1 Jul 2026, audits complete — **~5 weeks live** |
| Yield | Network rewards only | Collateral premium **+ Aave/Morpho base yield on idle capital** |
| Diversification vs [02](02-lending-router.md) | High — genuinely different source | **Reduced** — partly the same lending yield, reached indirectly |
| Adopters | Established curated wstETH vaults (e.g. Gauntlet) | Nexus Mutual, Cap, Liquid Lane; Midas first issuer, Fasanara initial curator |
| Risk | Slashing | Slashing **+ the routed lending venues' risk + V2's own newness** |

**Recommendation: target V1 for a first integration.** V2's capital efficiency is attractive, but
five weeks of production life is not enough to underwrite a strategy that will custody user funds
with slashing exposure, and V2's headline improvement — routing idle capital into Aave/Morpho — is
something we can already do directly and more transparently via [02](02-lending-router.md). Paying
Symbiotic's risk surface to reach Aave yield indirectly is a worse trade than reaching it directly.
Revisit V2 once it has a longer track record. See open question 1.

## Advantages

- **Congruent.** Symbiotic vaults are single-collateral: wstETH in, wstETH out. No basis risk
  against the pool's stETH-share debt, no swap on exit, and no oracle needed for `wstethOf` — the
  vault exposes `activeBalanceOf` directly, the same shape as reading an aToken balance in
  `AaveStrategy`.
- **Additive yield (V1).** Network rewards are paid for providing economic security, not as a
  function of lending supply/demand, so V1 earns in regimes where lending spreads compress. *(Under
  V2 this advantage is materially diluted — see the table.)*
- **wstETH is the dominant collateral already** (64.3%), so wstETH-specific curated vaults, risk
  tooling and integration paths are mature rather than experimental.
- **Slashing has been quiet in practice.** `mev-commit`, one of the few Symbiotic-secured networks
  with live slashing implemented, recorded zero incidents across 11 months with 7,813 validators.
  Evidence about operational maturity — explicitly *not* a guarantee.
- **Curator-mediated risk.** Depositing into a professionally-curated vault outsources
  network/operator selection to a risk manager rather than making it our contract's job.
- **No leverage, no liquidation, no swap, no MEV surface.**

## Disadvantages

- **Slashing is a real principal-loss mechanism and it is the one risk we cannot hedge.** If a
  network slashes, the user's wstETH is reduced but the pool's minted-stETH-share debt is **not**.
  The user then cannot repay in full from strategy proceeds, and the shortfall hits their stv
  principal. This is a different risk *shape* from every other congruent proposal here — where the
  worst case is underperformance, here it is principal destruction — and it must be surfaced very
  clearly at the product level, not buried in a risk disclosure.
- **`wstethOf` can go down.** Reading `activeBalanceOf` is the honest redeemable value and it
  decreases on slashing. This is the **first strategy in the set where `wstethOf` is non-monotonic**,
  so any downstream consumer assuming monotonicity (front-ends, [06](06-composite-router.md)'s
  aggregation, accounting jobs) needs auditing for that assumption.
- **Epoch-bounded exits make withdrawal timing non-deterministic.** A user withdrawing just after an
  epoch boundary waits nearly a full epoch, and that stacks with the pool's own `WithdrawalQueue`.
  Document the *combined* latency, not two separate numbers.
- **`finalizeRequestExit` becomes fail-until-ready** — closer to `MellowStrategy` than to
  `AaveStrategy`. Needs a `NotYetClaimable` revert plus an `isClaimable(requestId)` view so
  front-ends don't submit doomed transactions.
- **Reward distribution is per-network and heterogeneous.** Networks control their own reward
  mechanics, so there is no single `claimRewards()`; rewards may arrive in arbitrary tokens
  requiring a swap. Per-user claims of small balances are frequently gas-negative (overview §2.3.2).
- **Curator and vault-parameter risk.** Pinning the vault address at construction (repo convention)
  fixes *which vault*, not *what that vault does over time*. A curator can change backed
  networks/operators under us.
- **V2 adds risk rather than removing it, for our purposes** — routed lending exposure plus five
  weeks of production history. See the table.
- No Hoodi deployment; integration testing will be mock-based, following `DeployAaveMock.s.sol`.

## Implementation plan

**New interfaces** — `src/interfaces/symbiotic/`:
- `ISymbioticVault.sol` — `deposit(address onBehalfOf, uint256 amount)`,
  `withdraw(address claimer, uint256 amount)`, `claim(address recipient, uint256 epoch)`,
  `claimBatch(address recipient, uint256[] epochs)`, `activeBalanceOf(address)`,
  `activeShares`/`activeStake`, `currentEpoch()`, `epochDuration()`, `epochAt(uint48 timestamp)`,
  `collateral()`, `isWithdrawalsClaimed(uint256 epoch, address account)`.
- `ISymbioticSlasher.sol` — views only, to expose worst-case slashable exposure.
- `ISymbioticRewards.sol` (`IDefaultStakerRewards`) — reward claiming.
- **Pin explicitly to V1 or V2**; the interfaces differ and V2 is actively evolving.

**New contracts:**
- `src/strategy/SymbioticStrategy.sol` — `IStrategy`, `AllowList`, `FeaturePausable`,
  `StrategyCallForwarderRegistry`. Immutables: `POOL`, `WSTETH`, `SYMBIOTIC_VAULT`, and if rewards
  are in scope `REWARDS_DISTRIBUTOR`, `SWAP_ADAPTER`.
  Features: `SUPPLY_FEATURE` + `WITHDRAW_FEATURE`, mirroring `MellowStrategy`'s
  `SUPPLY_FEATURE`/`REDEEM_FEATURE` split — the right precedent for an async strategy.
  Constructor must assert `SYMBIOTIC_VAULT.collateral() == WSTETH`: cheap, and catches a
  catastrophic misconfiguration at deploy time.
- `src/factories/SymbioticStrategyFactory.sol` — `STRATEGY_ID = keccak256("strategy.symbiotic.v1")`;
  `deployBytes = abi.encode(bool allowListEnabled, address vault)`.

**Key signatures:**
```
supply(address referral, uint256 wstethToMint, bytes params)
  // deposit(onBehalfOf = forwarder, amount); no slippage, no minOut needed
requestExitByWsteth(uint256 wsteth, bytes params) returns (bytes32 requestId)
  // vault.withdraw(claimer = forwarder, wsteth); store { user, wsteth, epoch, finalized }
finalizeRequestExit(bytes32 requestId)
  // reverts NotYetClaimable if currentEpoch() <= request.epoch; else vault.claim(forwarder, epoch)
isClaimable(bytes32 requestId) view returns (bool)
claimableAt(bytes32 requestId) view returns (uint256 timestamp)   // for UIs
wstethOf(address user) view        // vault.activeBalanceOf(forwarder) — live, slashing-aware
maxSlashableOf(address user) view  // worst-case exposure, for disclosure
claimRewards(address user, bytes data)
```

**Steps:**
1. Settle V1 vs V2 and pick the target vault (open questions 1–2).
2. Interfaces + `MockSymbioticVault` in `test/mocks/` — must support epoch advancement **and a
   `slash(account, amount)` test hook**, since slashing behaviour is the entire risk story.
3. Implement supply + the epoch-aware request/finalize pair + views.
4. Rewards (open question 3) — deferrable to v2 without blocking the core strategy.
5. Tests — `test/unit/symbiotic/`: deposit/withdraw/claim happy path, claim-before-epoch reverts,
   claim-after-epoch succeeds, concurrent requests spanning epochs, batch claim,
   **slashing mid-position → `wstethOf` drops → `burnWsteth` of the full minted amount fails and the
   shortfall is observable** (the test that matters most), non-monotonic `wstethOf` explicitly
   asserted, pause gating, exit idempotency. Integration: forked mainnet against a real curated vault.
6. Deploy scripts + `config/mainnet-symbiotic.json`, plus a Hoodi mock deployment.
7. Document combined Symbiotic-epoch + Lido-withdrawal-queue exit latency.

## Open questions

1. **V1 or V2?** Recommend V1 for a first integration, per the table above. If you'd rather target
   V2, the proposal still stands but the diversification argument largely collapses into
   [02](02-lending-router.md) and the "5 weeks live" maturity question needs an explicit answer.
2. **Which vault/curator?** A Gauntlet-curated wstETH vault is the obvious V1 candidate. Do you have
   a preference or an existing relationship?
3. **Rewards in v1 or v2?** Recommend v1 ships claim-and-hold (rewards accumulate in the forwarder,
   user withdraws manually) and defers auto-compounding.
4. **How should slashing be surfaced?** The contract can't prevent it. Options: documented
   disclosure only; a `maxSlashableOf(user)` view so front-ends can show worst case; or a reduced
   per-strategy minting cap leaving repayment headroom. The last needs a pool change — see the
   shared prerequisite noted in [00 §6](00-overview.md).
