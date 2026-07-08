// src/factories/AaveStrategyFactory.sol
// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IStrategyFactory} from "src/interfaces/IStrategyFactory.sol";
import {AaveStrategy} from "src/strategy/AaveStrategy.sol";
import {StrategyCallForwarder} from "src/strategy/StrategyCallForwarder.sol";

contract AaveStrategyFactory is IStrategyFactory {
    bytes32 public immutable STRATEGY_ID = keccak256("strategy.aave.v1");

    address public immutable WSTETH;
    address public immutable AAVE_POOL;
    address public immutable STRATEGY_CALL_FORWARDER_IMPLEMENTATION;

    constructor(address wsteth_, address aavePool_) {
        WSTETH = wsteth_;
        AAVE_POOL = aavePool_;
        STRATEGY_CALL_FORWARDER_IMPLEMENTATION = address(new StrategyCallForwarder());
    }

    /// @inheritdoc IStrategyFactory
    function deploy(address pool, bytes calldata) external returns (address) {
        return address(
            new AaveStrategy(STRATEGY_ID, STRATEGY_CALL_FORWARDER_IMPLEMENTATION, pool, WSTETH, AAVE_POOL)
        );
    }
}