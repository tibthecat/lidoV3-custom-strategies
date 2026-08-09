<!-- canonical: https://docs.lido.fi/lido-v3-whitepaper -->

✨
      December 2025 Release

# Lido V3 Technical Paper

      Introducing stVaults — a new primitive that enables staking through user-defined validator setups, with optional
      stETH liquidity on top. The evolution of liquid staking.

        📄

          <strong>Authors:</strong> Eugene Pshenichnyy, Eugene Mamin, Max Merkulov, Alexey Potapkin

        📅

          <strong>Published:</strong> December 2025

## Executive Summary

**Lido V3** resolves the fundamental **control-versus-liquidity dilemma** in Ethereum staking through **stVaults** — isolated staking positions that give users control over validator choice, fee terms, and infrastructure, while retaining access to stETH liquidity.

:::tip Key Innovation
stVaults are non-custodial smart contracts that delegate ETH to chosen Node Operators while maintaining withdrawal credentials control. Stakers define key parameters: fees, MEV, sidecars, custody, insurance, and more.
:::

## Key Concepts

    🏛️

### stVaults

      Isolated staking positions enabling user-defined validator setups with optional stETH minting.
      Modular, sovereign building blocks for the staking economy.

  💧

### stETH Liquidity Layer

    Two ways to mint stETH: Core Pool (1:1 ratio) and stVaults (overcollateralized). Maintains fungibility while
    enabling diverse staking setups.

  🔒

### Overcollateralization

    Part of the stake is held back to mitigate slashing risk and preserve stETH fungibility. Health Factor and Reserve
    Ratio ensure protocol stability.

    ⚡

### Sovereignty

      Stakers retain a full exit path — similar in spirit to Dual Governance — and can freely disconnect and, 
      if necessary, ossify their stVault to opt out of upgrades.

## Supported Use Cases

The stVault architecture enables a wide range of staking strategies:

| Use Case                             | Description                                                                              |
| ------------------------------------ | ---------------------------------------------------------------------------------------- |
| **Delegation Liquid Staking**        | Node Operators attract stake directly and launch their own stVaults with stETH liquidity |
| **Custom Staking Strategies & LRTs** | Build custom portfolios, integrate restaking (Symbiotic), wrap stVaults (Mellow)         |
| **Leverage Staking**                 | Mint stETH, borrow more ETH, stake again — capital-efficient loops                       |
| **Institutional Staking**            | ETFs, ETPs, custodians maintain validator control without idle liquidity buffers         |

## Quick Links

  [📚 stVaults Doc Center](/run-on-lido/stvaults/)
  [📋 Deployed Contracts](/deployed-contracts/)
  <a
    href="https://research.lido.fi/t/lido-v3-design-implementation-proposal/10665"
    target="_blank"
    rel="noopener noreferrer"
  >
    💬 Research Forum
  </a>
  [🔧 Building Guide](/run-on-lido/stvaults/building-guides/basic-stvault)

---

## Full Technical Paper

The complete Lido V3 Technical Paper covers architecture, mechanisms, risks, and implementation details.

[PDF](/Lido_V3_Whitepaper.pdf)

## Document Contents

The technical paper includes the following sections:

1. **Introduction** — The control vs. liquidity dilemma in Ethereum staking
2. **stETH as the Liquidity Layer** — How Core Pool and stVaults link up
3. **stVaults** — Architecture, anatomy, shared layers, minting mechanics, fees, and sovereignty
4. **Core Pool** — Current state, anchoring role, and strengthening measures
5. **Known Risks** — Smart contract complexity, governance, slashing, liquidity, and oracle risks
6. **Appendix A** — User flows for opening positions, closing positions, and rebalancing
7. **Appendix B** — Risk Assessment Framework for evaluating validator risks

---

## Related Documentation

For implementation guides and technical details, see:

- [stVaults Doc Center](/run-on-lido/stvaults/) — Building guides and knowledge base
- [stVaults Integration Overview](/run-on-lido/stvaults/tech-documentation/integration-overview) — Technical integration details
- [stVaults Contracts Reference](/contracts/vault-hub) — Per-contract APIs and addresses
- [Deployed Contracts](/deployed-contracts/) — Production and testnet contract addresses
- [Predeposit Guarantee (PDG)](/run-on-lido/stvaults/tech-documentation/pdg) — Validator deposit security mechanism
