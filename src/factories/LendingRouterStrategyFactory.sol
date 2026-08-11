// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IStrategyFactory} from "src/interfaces/IStrategyFactory.sol";
import {LendingRouterStrategy} from "src/strategy/LendingRouterStrategy.sol";
import {StrategyCallForwarder} from "src/strategy/StrategyCallForwarder.sol";

/**
 * @title LendingRouterStrategyFactory
 * @notice Deploys LendingRouterStrategy implementations for Factory.createPoolFinish, mirroring
 *         AaveStrategyFactory. Venue adapters are deployed and wired per environment, then handed in
 *         through `deployBytes` — the factory itself is venue-agnostic.
 * @dev deployBytes = abi.encode(bool allowListEnabled, address[] initialAdapters, uint16
 *      defaultVenueId). The adapters are seeded at ids 0..len-1 (see LendingRouterStrategy).
 */
contract LendingRouterStrategyFactory is IStrategyFactory {
    bytes32 public immutable STRATEGY_ID = keccak256("strategy.lending-router.v1");

    address public immutable STRATEGY_CALL_FORWARDER_IMPLEMENTATION;

    constructor() {
        STRATEGY_CALL_FORWARDER_IMPLEMENTATION = address(new StrategyCallForwarder());
    }

    /// @inheritdoc IStrategyFactory
    function deploy(address pool, bytes calldata deployBytes) external returns (address) {
        (bool allowListEnabled, address[] memory initialAdapters, uint16 defaultVenueId) =
            abi.decode(deployBytes, (bool, address[], uint16));

        return address(
            new LendingRouterStrategy(
                STRATEGY_ID,
                STRATEGY_CALL_FORWARDER_IMPLEMENTATION,
                pool,
                initialAdapters,
                defaultVenueId,
                allowListEnabled
            )
        );
    }
}
