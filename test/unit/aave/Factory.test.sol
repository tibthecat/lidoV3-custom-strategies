// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {AaveStrategyFactory} from "src/factories/AaveStrategyFactory.sol";
import {AaveStrategy} from "src/strategy/AaveStrategy.sol";

import {SetupAaveStrategy} from "./SetupAaveStrategy.sol";

/**
 * @notice `Factory.createPoolFinish` deploys strategies exclusively through an IStrategyFactory,
 *         so a mis-wired factory silently produces a mis-configured strategy on a live pool.
 */
contract AaveStrategyFactoryTest is SetupAaveStrategy {
    AaveStrategyFactory public factory;

    function setUp() public override {
        super.setUp();
        factory = new AaveStrategyFactory(address(aavePool), address(aToken));
    }

    function test_Constructor_StoresAaveAddresses() public view {
        assertEq(factory.AAVE_POOL(), address(aavePool));
        assertEq(factory.A_TOKEN(), address(aToken));
        assertEq(factory.STRATEGY_ID(), keccak256("strategy.aave.v1"));
    }

    /// @dev The factory deploys its own forwarder implementation once and reuses it for every
    /// strategy it produces — the address feeds into deterministic forwarder derivation, so it
    /// must be a real contract and must not change between deployments.
    function test_Constructor_DeploysAReusableForwarderImplementation() public view {
        address impl = factory.STRATEGY_CALL_FORWARDER_IMPLEMENTATION();

        assertTrue(impl != address(0));
        assertGt(impl.code.length, 0);
    }

    function test_Deploy_WiresStrategyFromFactoryConfig() public {
        AaveStrategy deployed = AaveStrategy(factory.deploy(address(pool), abi.encode(false)));

        assertEq(deployed.STRATEGY_ID(), factory.STRATEGY_ID());
        assertEq(deployed.STRATEGY_CALL_FORWARDER_IMPL(), factory.STRATEGY_CALL_FORWARDER_IMPLEMENTATION());
        assertEq(deployed.POOL(), address(pool));
        assertEq(address(deployed.AAVE_POOL()), address(aavePool));
        assertEq(address(deployed.A_WSTETH()), address(aToken));
        assertEq(address(deployed.WSTETH()), address(wsteth));
        assertFalse(deployed.ALLOW_LIST_ENABLED());
    }

    function test_Deploy_DecodesAllowListFlagFromDeployBytes() public {
        AaveStrategy gated = AaveStrategy(factory.deploy(address(pool), abi.encode(true)));

        assertTrue(gated.ALLOW_LIST_ENABLED());
    }

    function test_Deploy_ProducesUninitializedImplementations() public {
        AaveStrategy deployed = AaveStrategy(factory.deploy(address(pool), abi.encode(false)));

        // What the factory returns is an implementation, not a proxy: Factory.sol puts it behind
        // an OssifiableProxy and calls initialize there. The implementation itself must be
        // permanently uninitializable.
        vm.expectRevert(abi.encodeWithSignature("InvalidInitialization()"));
        deployed.initialize(owner, owner);
    }

    function test_Deploy_TwiceProducesDistinctStrategiesSharingOneForwarderImpl() public {
        address first = factory.deploy(address(pool), abi.encode(false));
        address second = factory.deploy(address(pool), abi.encode(false));

        assertTrue(first != second);
        assertEq(
            AaveStrategy(first).STRATEGY_CALL_FORWARDER_IMPL(), AaveStrategy(second).STRATEGY_CALL_FORWARDER_IMPL()
        );
    }

    function test_Deploy_RevertWhenPoolIsZero() public {
        bytes memory deployBytes = abi.encode(false);

        vm.expectRevert(abi.encodeWithSelector(AaveStrategy.ZeroArgument.selector, "pool"));
        factory.deploy(address(0), deployBytes);
    }

    function test_Deploy_RevertWhenDeployBytesAreEmpty() public {
        vm.expectRevert();
        factory.deploy(address(pool), "");
    }
}
