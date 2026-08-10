// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";

import {Id, MarketParams} from "src/interfaces/morpho/IMorpho.sol";
import {MorphoLeverageStrategy} from "src/strategy/MorphoLeverageStrategy.sol";
import {StrategyCallForwarderRegistry} from "src/strategy/StrategyCallForwarderRegistry.sol";

import {SetupMorphoLeverageStrategy} from "./SetupMorphoLeverageStrategy.sol";

contract MorphoLeverageStrategyConstructorTest is SetupMorphoLeverageStrategy {
    // =================================================================================
    // CONSTRUCTOR
    // =================================================================================

    function test_Constructor_StoresImmutables() public view {
        assertEq(strategy.STRATEGY_ID(), STRATEGY_ID);
        assertEq(strategy.STRATEGY_CALL_FORWARDER_IMPL(), forwarderImpl);
        assertEq(strategy.POOL(), address(pool));
        assertEq(address(strategy.WSTETH()), address(wsteth));
        assertEq(address(strategy.MORPHO()), address(morpho));
        assertEq(address(strategy.WETH()), address(weth));
        assertEq(address(strategy.SWAP_ADAPTER()), address(swapAdapter));
        assertEq(strategy.MIN_HEALTH_FACTOR_WAD(), MIN_HEALTH_FACTOR_WAD);
        assertFalse(strategy.ALLOW_LIST_ENABLED());
    }

    function test_Constructor_StoresMarketComponents() public view {
        assertEq(strategy.MARKET_LOAN_TOKEN(), address(weth));
        assertEq(strategy.MARKET_COLLATERAL_TOKEN(), address(wsteth));
        assertEq(strategy.MARKET_ORACLE(), address(oracle));
        assertEq(strategy.MARKET_IRM(), MARKET_IRM);
        assertEq(strategy.MARKET_LLTV(), MARKET_LLTV);
    }

    /// @dev MARKET_ID must equal Morpho's own keying: keccak256(abi.encode(MarketParams)).
    function test_Constructor_ComputesMarketId() public view {
        bytes32 expected = keccak256(
            abi.encode(
                MarketParams({
                    loanToken: address(weth),
                    collateralToken: address(wsteth),
                    oracle: address(oracle),
                    irm: MARKET_IRM,
                    lltv: MARKET_LLTV
                })
            )
        );
        assertEq(Id.unwrap(strategy.MARKET_ID()), expected);
    }

    function test_Constructor_RevertWhenMinHealthFactorTooLow() public {
        MorphoLeverageStrategy.MorphoLeverageConfig memory cfg = _config(false, 1e18);
        vm.expectRevert(abi.encodeWithSelector(MorphoLeverageStrategy.ZeroArgument.selector, "minHealthFactorWad"));
        new MorphoLeverageStrategy(cfg);
    }

    function test_Constructor_RevertWhenLoanTokenIsNotWeth() public {
        MorphoLeverageStrategy.MorphoLeverageConfig memory cfg = _config(false, MIN_HEALTH_FACTOR_WAD);
        cfg.marketLoanToken = address(0xBEEF);
        vm.expectRevert(abi.encodeWithSelector(MorphoLeverageStrategy.MarketTokenMismatch.selector, "marketLoanToken"));
        new MorphoLeverageStrategy(cfg);
    }

    function test_Constructor_RevertWhenCollateralIsNotPoolWsteth() public {
        MorphoLeverageStrategy.MorphoLeverageConfig memory cfg = _config(false, MIN_HEALTH_FACTOR_WAD);
        cfg.marketCollateralToken = address(0xBEEF);
        vm.expectRevert(
            abi.encodeWithSelector(MorphoLeverageStrategy.MarketTokenMismatch.selector, "marketCollateralToken")
        );
        new MorphoLeverageStrategy(cfg);
    }

    function test_Constructor_RevertWhenStrategyIdIsZero() public {
        MorphoLeverageStrategy.MorphoLeverageConfig memory cfg = _config(false, MIN_HEALTH_FACTOR_WAD);
        cfg.strategyId = bytes32(0);
        vm.expectRevert(
            abi.encodeWithSelector(StrategyCallForwarderRegistry.CallForwarderZeroArgument.selector, "_strategyId")
        );
        new MorphoLeverageStrategy(cfg);
    }

    function test_Constructor_HonorsAllowListFlag() public {
        MorphoLeverageStrategy gated = _deployStrategy(true, MIN_HEALTH_FACTOR_WAD);
        assertTrue(gated.ALLOW_LIST_ENABLED());
    }

    // =================================================================================
    // INITIALIZE
    // =================================================================================

    function test_Initialize_RevertOnImplementation() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        strategyImpl.initialize(owner, owner);
    }

    function test_Initialize_RevertWhenCalledTwice() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        strategy.initialize(owner, owner);
    }

    function test_Initialize_RevertWhenAdminIsZero() public {
        MorphoLeverageStrategy fresh = MorphoLeverageStrategy(payable(new ERC1967Proxy(address(strategyImpl), "")));
        vm.expectRevert(abi.encodeWithSelector(MorphoLeverageStrategy.ZeroArgument.selector, "_admin"));
        fresh.initialize(address(0), owner);
    }

    function test_Initialize_GrantsAdminAndAllowListManager() public view {
        assertTrue(strategy.hasRole(strategy.DEFAULT_ADMIN_ROLE(), owner));
        assertTrue(strategy.hasRole(strategy.ALLOW_LIST_MANAGER_ROLE(), owner));
    }

    function test_Initialize_GrantsSupplyPauserWhenProvided() public {
        MorphoLeverageStrategy fresh = MorphoLeverageStrategy(payable(new ERC1967Proxy(address(strategyImpl), "")));
        address pauser = makeAddr("pauser");
        fresh.initialize(owner, pauser);
        assertTrue(fresh.hasRole(fresh.SUPPLY_PAUSE_ROLE(), pauser));
    }

    function test_Initialize_SkipsSupplyPauserWhenZero() public {
        MorphoLeverageStrategy fresh = MorphoLeverageStrategy(payable(new ERC1967Proxy(address(strategyImpl), "")));
        fresh.initialize(owner, address(0));
        assertEq(fresh.getRoleMemberCount(fresh.SUPPLY_PAUSE_ROLE()), 0);
        assertEq(fresh.getRoleMemberCount(fresh.SUPPLY_RESUME_ROLE()), 0, "resume role is never granted on init");
    }

    /// @dev The whole point of pausing in initialize() rather than the constructor: the PROXY comes
    /// up paused. (Contrast AaveStrategy, whose constructor pause only reaches the implementation.)
    function test_Initialize_PausesSupplyOnProxy() public {
        MorphoLeverageStrategy fresh = MorphoLeverageStrategy(payable(new ERC1967Proxy(address(strategyImpl), "")));
        fresh.initialize(owner, owner);
        assertTrue(fresh.isFeaturePaused(fresh.SUPPLY_FEATURE()), "proxy should ship paused");
    }
}
