// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IStrategyFactory} from "src/interfaces/IStrategyFactory.sol";

import {ISwapAdapter} from "src/interfaces/ISwapAdapter.sol";
import {IAavePool} from "src/interfaces/aave/IAavePool.sol";
import {AaveLeverageStrategy} from "src/strategy/AaveLeverageStrategy.sol";
import {StrategyCallForwarder} from "src/strategy/StrategyCallForwarder.sol";

contract AaveLeverageStrategyFactory is IStrategyFactory {
    bytes32 public immutable STRATEGY_ID = keccak256("strategy.aave-leverage.v1");

    IAavePool public immutable AAVE_POOL;
    address public immutable A_TOKEN;
    address public immutable WETH;
    address public immutable DEBT_WETH;
    ISwapAdapter public immutable SWAP_ADAPTER;
    address public immutable STRATEGY_CALL_FORWARDER_IMPLEMENTATION;

    /// @dev Which Aave efficiency-mode category the deployed strategies opt their forwarders into,
    /// or 0 for none. A property of the target market rather than of an individual pool — Core and
    /// Prime number their categories independently — so it sits here alongside the other
    /// market-level addresses rather than in per-deployment `deployBytes`.
    uint8 public immutable E_MODE_CATEGORY_ID;

    constructor(
        address aavePool_,
        address aToken_,
        address weth_,
        address debtWeth_,
        address swapAdapter_,
        uint8 eModeCategoryId_
    ) {
        AAVE_POOL = IAavePool(aavePool_);
        A_TOKEN = aToken_;
        WETH = weth_;
        DEBT_WETH = debtWeth_;
        SWAP_ADAPTER = ISwapAdapter(swapAdapter_);
        E_MODE_CATEGORY_ID = eModeCategoryId_;
        STRATEGY_CALL_FORWARDER_IMPLEMENTATION = address(new StrategyCallForwarder());
    }

    /// @inheritdoc IStrategyFactory
    /// @dev deployBytes = abi.encode(bool allowListEnabled, uint256 minHealthFactorWad).
    function deploy(address pool, bytes calldata deployBytes) external returns (address) {
        (bool allowListEnabled, uint256 minHealthFactorWad) = abi.decode(deployBytes, (bool, uint256));

        return address(
            new AaveLeverageStrategy(
                AaveLeverageStrategy.AaveLeverageConfig({
                    strategyId: STRATEGY_ID,
                    strategyCallForwarderImpl: STRATEGY_CALL_FORWARDER_IMPLEMENTATION,
                    pool: pool,
                    aavePool: AAVE_POOL,
                    aToken: A_TOKEN,
                    weth: WETH,
                    debtWeth: DEBT_WETH,
                    swapAdapter: SWAP_ADAPTER,
                    allowListEnabled: allowListEnabled,
                    minHealthFactorWad: minHealthFactorWad,
                    eModeCategoryId: E_MODE_CATEGORY_ID
                })
            )
        );
    }
}
