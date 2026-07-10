// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IStrategyFactory} from "src/interfaces/IStrategyFactory.sol";
import {AaveStrategy} from "src/strategy/AaveStrategy.sol";
import {StrategyCallForwarder} from "src/strategy/StrategyCallForwarder.sol";

contract AaveStrategyFactory is IStrategyFactory {
    bytes32 public immutable STRATEGY_ID = keccak256("strategy.aave.v1");

    address public immutable AAVE_POOL;
    address public immutable A_TOKEN;
    address public immutable STRATEGY_CALL_FORWARDER_IMPLEMENTATION;

    constructor(address aavePool_, address aToken_) {
        AAVE_POOL = aavePool_;
        A_TOKEN = aToken_;
        STRATEGY_CALL_FORWARDER_IMPLEMENTATION = address(new StrategyCallForwarder());
    }

    /// @inheritdoc IStrategyFactory
    function deploy(address pool, bytes calldata deployBytes) external returns (address) {
        return address(
            new AaveStrategy(
                STRATEGY_ID,
                STRATEGY_CALL_FORWARDER_IMPLEMENTATION,
                pool,
                AAVE_POOL,
                A_TOKEN,
                abi.decode(deployBytes, (bool))
            )
        );
    }
}
