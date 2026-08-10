// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IStrategyFactory} from "src/interfaces/IStrategyFactory.sol";
import {ISwapAdapter} from "src/interfaces/ISwapAdapter.sol";
import {MorphoLeverageStrategy} from "src/strategy/MorphoLeverageStrategy.sol";
import {StrategyCallForwarder} from "src/strategy/StrategyCallForwarder.sol";

/// @title MorphoLeverageStrategyFactory
/// @notice Deploys MorphoLeverageStrategy implementations for Factory.createPoolFinish, mirroring
/// AaveStrategyFactory. The Morpho market and its peripheral wiring (Morpho singleton, WETH, swap
/// adapter, health-factor floor, and the immutable market tuple) are fixed at factory-deploy time;
/// only `pool` and the allowlist flag vary per pool. The collateral token is the canonical Lido
/// wstETH, the same across every pool, so it is pinned here and re-validated against the pool's
/// wstETH inside the strategy constructor.
contract MorphoLeverageStrategyFactory is IStrategyFactory {
    bytes32 public immutable STRATEGY_ID = keccak256("strategy.morpho-leverage.v1");

    address public immutable MORPHO;
    address public immutable WETH;
    address public immutable SWAP_ADAPTER;
    uint256 public immutable MIN_HEALTH_FACTOR_WAD;

    address public immutable MARKET_LOAN_TOKEN;
    address public immutable MARKET_COLLATERAL_TOKEN;
    address public immutable MARKET_ORACLE;
    address public immutable MARKET_IRM;
    uint256 public immutable MARKET_LLTV;

    address public immutable STRATEGY_CALL_FORWARDER_IMPLEMENTATION;

    struct FactoryConfig {
        address morpho;
        address weth;
        address swapAdapter;
        uint256 minHealthFactorWad;
        address marketLoanToken;
        address marketCollateralToken;
        address marketOracle;
        address marketIrm;
        uint256 marketLltv;
    }

    constructor(FactoryConfig memory cfg) {
        MORPHO = cfg.morpho;
        WETH = cfg.weth;
        SWAP_ADAPTER = cfg.swapAdapter;
        MIN_HEALTH_FACTOR_WAD = cfg.minHealthFactorWad;
        MARKET_LOAN_TOKEN = cfg.marketLoanToken;
        MARKET_COLLATERAL_TOKEN = cfg.marketCollateralToken;
        MARKET_ORACLE = cfg.marketOracle;
        MARKET_IRM = cfg.marketIrm;
        MARKET_LLTV = cfg.marketLltv;

        STRATEGY_CALL_FORWARDER_IMPLEMENTATION = address(new StrategyCallForwarder());
    }

    /// @inheritdoc IStrategyFactory
    function deploy(address pool, bytes calldata deployBytes) external returns (address) {
        return address(
            new MorphoLeverageStrategy(
                MorphoLeverageStrategy.MorphoLeverageConfig({
                    strategyId: STRATEGY_ID,
                    strategyCallForwarderImpl: STRATEGY_CALL_FORWARDER_IMPLEMENTATION,
                    pool: pool,
                    morpho: MORPHO,
                    weth: WETH,
                    swapAdapter: ISwapAdapter(SWAP_ADAPTER),
                    minHealthFactorWad: MIN_HEALTH_FACTOR_WAD,
                    marketLoanToken: MARKET_LOAN_TOKEN,
                    marketCollateralToken: MARKET_COLLATERAL_TOKEN,
                    marketOracle: MARKET_ORACLE,
                    marketIrm: MARKET_IRM,
                    marketLltv: MARKET_LLTV,
                    allowListEnabled: abi.decode(deployBytes, (bool))
                })
            )
        );
    }
}
