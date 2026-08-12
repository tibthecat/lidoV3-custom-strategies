// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IStrategyFactory} from "src/interfaces/IStrategyFactory.sol";
import {ISymbioticVault} from "src/interfaces/symbiotic/ISymbioticVault.sol";
import {StrategyCallForwarder} from "src/strategy/StrategyCallForwarder.sol";
import {SymbioticStrategy} from "src/strategy/SymbioticStrategy.sol";

/**
 * @title SymbioticStrategyFactory
 * @notice Deploys {SymbioticStrategy} implementations for `Factory.createPoolFinish`.
 * @dev Mirrors {MellowStrategyFactory}/{AaveStrategyFactory}: the venue (the Symbiotic V1 vault) is a
 *      constructor immutable, so a factory instance is pinned to one curated vault and `deployBytes`
 *      carries only the allow-list flag. Point at a different vault by deploying a new factory. The
 *      strategy's own constructor asserts `vault.collateral() == pool.WSTETH()`, so a wrong-collateral
 *      vault fails loudly at deploy time — see docs/strategy-proposals/05-symbiotic-restaking.md.
 */
contract SymbioticStrategyFactory is IStrategyFactory {
    bytes32 public immutable STRATEGY_ID = keccak256("strategy.symbiotic.v1");

    address public immutable VAULT;
    address public immutable STRATEGY_CALL_FORWARDER_IMPLEMENTATION;

    constructor(address vault_) {
        VAULT = vault_;
        STRATEGY_CALL_FORWARDER_IMPLEMENTATION = address(new StrategyCallForwarder());
    }

    /// @inheritdoc IStrategyFactory
    /// @param deployBytes ABI-encoded `(bool allowListEnabled)`.
    function deploy(address pool, bytes calldata deployBytes) external returns (address) {
        return address(
            new SymbioticStrategy(
                STRATEGY_ID,
                STRATEGY_CALL_FORWARDER_IMPLEMENTATION,
                pool,
                ISymbioticVault(VAULT),
                abi.decode(deployBytes, (bool))
            )
        );
    }
}
