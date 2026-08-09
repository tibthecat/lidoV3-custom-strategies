// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {AaveLeverageStrategyFactory} from "src/factories/AaveLeverageStrategyFactory.sol";
import {AaveLeverageStrategy} from "src/strategy/AaveLeverageStrategy.sol";

import {SetupAaveLeverageStrategy} from "./SetupAaveLeverageStrategy.sol";

contract AaveLeverageStrategyFactoryTest is SetupAaveLeverageStrategy {
    AaveLeverageStrategyFactory public factory;

    function setUp() public override {
        super.setUp();
        factory = new AaveLeverageStrategyFactory(
            address(aavePool), address(aToken), address(weth), address(debtWeth), address(swapAdapter), eModeCategoryId
        );
    }

    function test_Constructor_StoresConfiguration() public view {
        assertEq(address(factory.AAVE_POOL()), address(aavePool));
        assertEq(factory.A_TOKEN(), address(aToken));
        assertEq(factory.WETH(), address(weth));
        assertEq(factory.DEBT_WETH(), address(debtWeth));
        assertEq(address(factory.SWAP_ADAPTER()), address(swapAdapter));
        assertEq(factory.E_MODE_CATEGORY_ID(), eModeCategoryId);
        assertEq(factory.STRATEGY_ID(), keccak256("strategy.aave-leverage.v1"));
    }

    /// @dev The two Aave strategy families must not share a strategy id, or their per-user
    /// forwarder addresses would collide for a user active in both.
    function test_StrategyId_DiffersFromPlainAaveStrategy() public view {
        assertTrue(factory.STRATEGY_ID() != keccak256("strategy.aave.v1"));
    }

    function test_Constructor_DeploysAReusableForwarderImplementation() public view {
        address impl = factory.STRATEGY_CALL_FORWARDER_IMPLEMENTATION();

        assertTrue(impl != address(0));
        assertGt(impl.code.length, 0);
    }

    function test_Deploy_WiresStrategyFromFactoryConfig() public {
        AaveLeverageStrategy deployed =
            AaveLeverageStrategy(payable(factory.deploy(address(pool), abi.encode(false, MIN_HEALTH_FACTOR_WAD))));

        assertEq(deployed.STRATEGY_ID(), factory.STRATEGY_ID());
        assertEq(deployed.STRATEGY_CALL_FORWARDER_IMPL(), factory.STRATEGY_CALL_FORWARDER_IMPLEMENTATION());
        assertEq(deployed.POOL(), address(pool));
        assertEq(address(deployed.AAVE_POOL()), address(aavePool));
        assertEq(address(deployed.A_WSTETH()), address(aToken));
        assertEq(address(deployed.WETH()), address(weth));
        assertEq(address(deployed.DEBT_WETH()), address(debtWeth));
        assertEq(address(deployed.SWAP_ADAPTER()), address(swapAdapter));
        assertEq(address(deployed.WSTETH()), address(wsteth));
        assertEq(deployed.MIN_HEALTH_FACTOR_WAD(), MIN_HEALTH_FACTOR_WAD);
        assertEq(deployed.E_MODE_CATEGORY_ID(), eModeCategoryId);
        assertFalse(deployed.ALLOW_LIST_ENABLED());
    }

    function test_Deploy_DecodesBothDeployBytesFields() public {
        uint256 minHealthFactor = 1.5e18;

        AaveLeverageStrategy deployed =
            AaveLeverageStrategy(payable(factory.deploy(address(pool), abi.encode(true, minHealthFactor))));

        assertTrue(deployed.ALLOW_LIST_ENABLED());
        assertEq(deployed.MIN_HEALTH_FACTOR_WAD(), minHealthFactor);
    }

    /// @dev A config that would leave no margin above Aave's liquidation point must be rejected at
    /// deploy time, not silently accepted onto a live pool.
    function test_Deploy_RevertWhenMinHealthFactorIsNotAboveOne() public {
        bytes memory deployBytes = abi.encode(false, uint256(1e18));

        vm.expectRevert(abi.encodeWithSelector(AaveLeverageStrategy.ZeroArgument.selector, "minHealthFactorWad"));
        factory.deploy(address(pool), deployBytes);
    }

    function test_Deploy_RevertWhenPoolIsZero() public {
        bytes memory deployBytes = abi.encode(false, MIN_HEALTH_FACTOR_WAD);

        // The constructor reads WSTETH() off the pool, so a zero pool cannot produce a strategy.
        vm.expectRevert();
        factory.deploy(address(0), deployBytes);
    }

    function test_Deploy_RevertWhenDeployBytesAreEmpty() public {
        vm.expectRevert();
        factory.deploy(address(pool), "");
    }

    function test_Deploy_ProducesUninitializedImplementations() public {
        AaveLeverageStrategy deployed =
            AaveLeverageStrategy(payable(factory.deploy(address(pool), abi.encode(false, MIN_HEALTH_FACTOR_WAD))));

        vm.expectRevert(abi.encodeWithSignature("InvalidInitialization()"));
        deployed.initialize(owner, owner);
    }
}
