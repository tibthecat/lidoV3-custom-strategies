// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";

import {ISwapAdapter} from "src/interfaces/ISwapAdapter.sol";
import {IAavePool} from "src/interfaces/aave/IAavePool.sol";
import {AaveLeverageStrategy} from "src/strategy/AaveLeverageStrategy.sol";
import {StrategyCallForwarderRegistry} from "src/strategy/StrategyCallForwarderRegistry.sol";

import {SetupAaveLeverageStrategy} from "./SetupAaveLeverageStrategy.sol";

contract AaveLeverageStrategyConstructorTest is SetupAaveLeverageStrategy {
    function _cfg() internal view returns (AaveLeverageStrategy.AaveLeverageConfig memory) {
        return _config(false, MIN_HEALTH_FACTOR_WAD);
    }

    // =================================================================================
    // CONSTRUCTOR
    // =================================================================================

    function test_Constructor_StoresImmutables() public view {
        assertEq(strategy.STRATEGY_ID(), STRATEGY_ID);
        assertEq(strategy.STRATEGY_CALL_FORWARDER_IMPL(), forwarderImpl);
        assertEq(strategy.POOL(), address(pool));
        assertEq(address(strategy.WSTETH()), address(wsteth), "wstETH is derived from the pool");
        assertEq(address(strategy.AAVE_POOL()), address(aavePool));
        assertEq(address(strategy.A_WSTETH()), address(aToken));
        assertEq(address(strategy.WETH()), address(weth));
        assertEq(address(strategy.DEBT_WETH()), address(debtWeth));
        assertEq(address(strategy.SWAP_ADAPTER()), address(swapAdapter));
        assertEq(strategy.MIN_HEALTH_FACTOR_WAD(), MIN_HEALTH_FACTOR_WAD);
        assertFalse(strategy.ALLOW_LIST_ENABLED());
    }

    function test_Constructor_RevertWhenStrategyIdIsZero() public {
        AaveLeverageStrategy.AaveLeverageConfig memory cfg = _cfg();
        cfg.strategyId = bytes32(0);

        vm.expectRevert(
            abi.encodeWithSelector(StrategyCallForwarderRegistry.CallForwarderZeroArgument.selector, "_strategyId")
        );
        new AaveLeverageStrategy(cfg);
    }

    function test_Constructor_RevertWhenForwarderImplIsZero() public {
        AaveLeverageStrategy.AaveLeverageConfig memory cfg = _cfg();
        cfg.strategyCallForwarderImpl = address(0);

        vm.expectRevert(
            abi.encodeWithSelector(
                StrategyCallForwarderRegistry.CallForwarderZeroArgument.selector, "_strategyCallForwarderImpl"
            )
        );
        new AaveLeverageStrategy(cfg);
    }

    function test_Constructor_RevertWhenAavePoolIsZero() public {
        AaveLeverageStrategy.AaveLeverageConfig memory cfg = _cfg();
        cfg.aavePool = IAavePool(address(0));

        vm.expectRevert(abi.encodeWithSelector(AaveLeverageStrategy.ZeroArgument.selector, "aavePool"));
        new AaveLeverageStrategy(cfg);
    }

    function test_Constructor_RevertWhenATokenIsZero() public {
        AaveLeverageStrategy.AaveLeverageConfig memory cfg = _cfg();
        cfg.aToken = address(0);

        vm.expectRevert(abi.encodeWithSelector(AaveLeverageStrategy.ZeroArgument.selector, "aToken"));
        new AaveLeverageStrategy(cfg);
    }

    function test_Constructor_RevertWhenWethIsZero() public {
        AaveLeverageStrategy.AaveLeverageConfig memory cfg = _cfg();
        cfg.weth = address(0);

        vm.expectRevert(abi.encodeWithSelector(AaveLeverageStrategy.ZeroArgument.selector, "weth"));
        new AaveLeverageStrategy(cfg);
    }

    function test_Constructor_RevertWhenDebtWethIsZero() public {
        AaveLeverageStrategy.AaveLeverageConfig memory cfg = _cfg();
        cfg.debtWeth = address(0);

        vm.expectRevert(abi.encodeWithSelector(AaveLeverageStrategy.ZeroArgument.selector, "debtWeth"));
        new AaveLeverageStrategy(cfg);
    }

    function test_Constructor_RevertWhenSwapAdapterIsZero() public {
        AaveLeverageStrategy.AaveLeverageConfig memory cfg = _cfg();
        cfg.swapAdapter = ISwapAdapter(address(0));

        vm.expectRevert(abi.encodeWithSelector(AaveLeverageStrategy.ZeroArgument.selector, "swapAdapter"));
        new AaveLeverageStrategy(cfg);
    }

    /// @dev A floor at or below 1e18 would be no floor at all — 1e18 is Aave's own liquidation
    /// point, so the position would only be rejected once it is already liquidatable.
    function test_Constructor_RevertWhenMinHealthFactorIsNotAboveOne() public {
        AaveLeverageStrategy.AaveLeverageConfig memory cfg = _cfg();

        cfg.minHealthFactorWad = 1e18;
        vm.expectRevert(abi.encodeWithSelector(AaveLeverageStrategy.ZeroArgument.selector, "minHealthFactorWad"));
        new AaveLeverageStrategy(cfg);

        cfg.minHealthFactorWad = 0;
        vm.expectRevert(abi.encodeWithSelector(AaveLeverageStrategy.ZeroArgument.selector, "minHealthFactorWad"));
        new AaveLeverageStrategy(cfg);
    }

    function test_Constructor_AcceptsMinHealthFactorJustAboveOne() public {
        AaveLeverageStrategy.AaveLeverageConfig memory cfg = _cfg();
        cfg.minHealthFactorWad = 1e18 + 1;

        AaveLeverageStrategy deployed = new AaveLeverageStrategy(cfg);

        assertEq(deployed.MIN_HEALTH_FACTOR_WAD(), 1e18 + 1);
    }

    function test_Constructor_PausesSupplyOnImplementationOnly() public view {
        assertTrue(strategyImpl.isFeaturePaused(strategyImpl.SUPPLY_FEATURE()));
        assertFalse(strategy.isFeaturePaused(strategy.SUPPLY_FEATURE()));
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
        AaveLeverageStrategy fresh = AaveLeverageStrategy(payable(new ERC1967Proxy(address(strategyImpl), "")));

        vm.expectRevert(abi.encodeWithSelector(AaveLeverageStrategy.ZeroArgument.selector, "_admin"));
        fresh.initialize(address(0), owner);
    }

    function test_Initialize_GrantsRoles() public view {
        assertTrue(strategy.hasRole(strategy.DEFAULT_ADMIN_ROLE(), owner));
        assertTrue(strategy.hasRole(strategy.ALLOW_LIST_MANAGER_ROLE(), owner));
        assertTrue(strategy.hasRole(strategy.SUPPLY_PAUSE_ROLE(), owner));
    }

    // =================================================================================
    // receive()
    // =================================================================================

    /// @dev ETH is only ever expected from IWETH.withdraw() during a build. Anything else would be
    /// stuck with no recovery path, so it is rejected outright.
    function test_Receive_RejectsEthFromAnyoneButWeth() public {
        vm.deal(alice, 1 ether);

        vm.prank(alice);
        (bool ok, bytes memory reason) = address(strategy).call{value: 1 ether}("");

        assertFalse(ok);
        assertEq(bytes4(reason), AaveLeverageStrategy.UnexpectedETH.selector);
        assertEq(address(strategy).balance, 0);
    }

    function test_Receive_AcceptsEthFromWeth() public {
        vm.deal(address(weth), 1 ether);

        vm.prank(address(weth));
        (bool ok,) = address(strategy).call{value: 1 ether}("");

        assertTrue(ok);
        assertEq(address(strategy).balance, 1 ether);
    }
}
