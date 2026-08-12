// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {SymbioticStrategyFactory} from "src/factories/SymbioticStrategyFactory.sol";
import {SymbioticStrategy} from "src/strategy/SymbioticStrategy.sol";

import {MockSymbioticVault} from "test/mocks/MockSymbioticVault.sol";
import {MockWstETH} from "test/mocks/MockWstETH.sol";

import {SetupSymbioticStrategy} from "./SetupSymbioticStrategy.sol";

/**
 * @notice `Factory.createPoolFinish` deploys strategies exclusively through an IStrategyFactory, so a
 *         mis-wired factory silently produces a mis-configured strategy on a live pool.
 */
contract SymbioticStrategyFactoryTest is SetupSymbioticStrategy {
    SymbioticStrategyFactory public factory;

    function setUp() public override {
        super.setUp();
        factory = new SymbioticStrategyFactory(address(symbioticVault));
    }

    function test_Constructor_StoresVaultAndStrategyId() public view {
        assertEq(factory.VAULT(), address(symbioticVault));
        assertEq(factory.STRATEGY_ID(), keccak256("strategy.symbiotic.v1"));
    }

    /// @dev The factory deploys its own forwarder implementation once and reuses it for every strategy
    /// it produces — the address feeds deterministic forwarder derivation, so it must be a real
    /// contract and must not change between deployments.
    function test_Constructor_DeploysAReusableForwarderImplementation() public view {
        address impl = factory.STRATEGY_CALL_FORWARDER_IMPLEMENTATION();

        assertTrue(impl != address(0));
        assertGt(impl.code.length, 0);
    }

    function test_Deploy_WiresStrategyFromFactoryConfig() public {
        SymbioticStrategy deployed = SymbioticStrategy(factory.deploy(address(pool), abi.encode(false)));

        assertEq(deployed.STRATEGY_ID(), factory.STRATEGY_ID());
        assertEq(deployed.STRATEGY_CALL_FORWARDER_IMPL(), factory.STRATEGY_CALL_FORWARDER_IMPLEMENTATION());
        assertEq(deployed.POOL(), address(pool));
        assertEq(address(deployed.SYMBIOTIC_VAULT()), address(symbioticVault));
        assertEq(address(deployed.WSTETH()), address(wsteth));
        assertFalse(deployed.ALLOW_LIST_ENABLED());
    }

    function test_Deploy_DecodesAllowListFlagFromDeployBytes() public {
        SymbioticStrategy gated = SymbioticStrategy(factory.deploy(address(pool), abi.encode(true)));

        assertTrue(gated.ALLOW_LIST_ENABLED());
    }

    function test_Deploy_ProducesUninitializedImplementations() public {
        SymbioticStrategy deployed = SymbioticStrategy(factory.deploy(address(pool), abi.encode(false)));

        // What the factory returns is an implementation, not a proxy: Factory.sol puts it behind an
        // OssifiableProxy and calls initialize there. The implementation itself must be permanently
        // uninitializable.
        vm.expectRevert(abi.encodeWithSignature("InvalidInitialization()"));
        deployed.initialize(owner, owner);
    }

    function test_Deploy_TwiceProducesDistinctStrategiesSharingOneForwarderImpl() public {
        address first = factory.deploy(address(pool), abi.encode(false));
        address second = factory.deploy(address(pool), abi.encode(false));

        assertTrue(first != second);
        assertEq(
            SymbioticStrategy(first).STRATEGY_CALL_FORWARDER_IMPL(),
            SymbioticStrategy(second).STRATEGY_CALL_FORWARDER_IMPL()
        );
    }

    /// @dev The strategy constructor's collateral guard fires through the factory too: a factory pinned
    /// to a wrong-collateral vault cannot produce a strategy on this pool.
    function test_Deploy_RevertWhenVaultCollateralMismatch() public {
        MockWstETH otherToken = new MockWstETH(address(steth));
        MockSymbioticVault wrongVault = new MockSymbioticVault(address(otherToken), EPOCH_DURATION);
        SymbioticStrategyFactory wrongFactory = new SymbioticStrategyFactory(address(wrongVault));

        vm.expectRevert(SymbioticStrategy.CollateralMismatch.selector);
        wrongFactory.deploy(address(pool), abi.encode(false));
    }

    function test_Deploy_RevertWhenPoolIsZero() public {
        vm.expectRevert(abi.encodeWithSelector(SymbioticStrategy.ZeroArgument.selector, "pool"));
        factory.deploy(address(0), abi.encode(false));
    }

    function test_Deploy_RevertWhenDeployBytesAreEmpty() public {
        vm.expectRevert();
        factory.deploy(address(pool), "");
    }
}
