// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";

import {AaveStrategy} from "src/strategy/AaveStrategy.sol";
import {StrategyCallForwarderRegistry} from "src/strategy/StrategyCallForwarderRegistry.sol";

import {SetupAaveStrategy} from "./SetupAaveStrategy.sol";

contract AaveStrategyConstructorTest is SetupAaveStrategy {
    // =================================================================================
    // CONSTRUCTOR
    // =================================================================================

    function test_Constructor_StoresImmutables() public view {
        assertEq(strategy.STRATEGY_ID(), STRATEGY_ID);
        assertEq(strategy.STRATEGY_CALL_FORWARDER_IMPL(), forwarderImpl);
        assertEq(strategy.POOL(), address(pool));
        assertEq(address(strategy.AAVE_POOL()), address(aavePool));
        assertEq(address(strategy.A_WSTETH()), address(aToken));
        assertFalse(strategy.ALLOW_LIST_ENABLED());
    }

    /// @dev WSTETH is not passed in — it is read off the pool at construction time.
    function test_Constructor_DerivesWstethFromPool() public view {
        assertEq(address(strategy.WSTETH()), address(wsteth));
    }

    function test_Constructor_HonorsAllowListFlag() public {
        AaveStrategy gated = _deployStrategy(true);

        assertTrue(gated.ALLOW_LIST_ENABLED());
    }

    function test_Constructor_RevertWhenStrategyIdIsZero() public {
        vm.expectRevert(
            abi.encodeWithSelector(StrategyCallForwarderRegistry.CallForwarderZeroArgument.selector, "_strategyId")
        );
        new AaveStrategy(bytes32(0), forwarderImpl, address(pool), address(aavePool), address(aToken), false);
    }

    function test_Constructor_RevertWhenForwarderImplIsZero() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                StrategyCallForwarderRegistry.CallForwarderZeroArgument.selector, "_strategyCallForwarderImpl"
            )
        );
        new AaveStrategy(STRATEGY_ID, address(0), address(pool), address(aavePool), address(aToken), false);
    }

    function test_Constructor_RevertWhenPoolIsZero() public {
        vm.expectRevert(abi.encodeWithSelector(AaveStrategy.ZeroArgument.selector, "pool"));
        new AaveStrategy(STRATEGY_ID, forwarderImpl, address(0), address(aavePool), address(aToken), false);
    }

    function test_Constructor_RevertWhenAavePoolIsZero() public {
        vm.expectRevert(abi.encodeWithSelector(AaveStrategy.ZeroArgument.selector, "aavePool"));
        new AaveStrategy(STRATEGY_ID, forwarderImpl, address(pool), address(0), address(aToken), false);
    }

    function test_Constructor_RevertWhenATokenIsZero() public {
        vm.expectRevert(abi.encodeWithSelector(AaveStrategy.ZeroArgument.selector, "aToken"));
        new AaveStrategy(STRATEGY_ID, forwarderImpl, address(pool), address(aavePool), address(0), false);
    }

    /// @dev The constructor pauses SUPPLY_FEATURE, but that write lands in the implementation's
    /// own storage. Pin both halves of that behavior — the proxy is what users actually call, and
    /// it comes up unpaused.
    function test_Constructor_PausesSupplyOnImplementationOnly() public view {
        assertTrue(strategyImpl.isFeaturePaused(strategyImpl.SUPPLY_FEATURE()), "implementation should be paused");
        assertFalse(strategy.isFeaturePaused(strategy.SUPPLY_FEATURE()), "proxy should start unpaused");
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
        AaveStrategy fresh = AaveStrategy(payable(new ERC1967Proxy(address(strategyImpl), "")));

        vm.expectRevert(abi.encodeWithSelector(AaveStrategy.ZeroArgument.selector, "_admin"));
        fresh.initialize(address(0), owner);
    }

    function test_Initialize_GrantsAdminAndAllowListManager() public view {
        assertTrue(strategy.hasRole(strategy.DEFAULT_ADMIN_ROLE(), owner));
        assertTrue(strategy.hasRole(strategy.ALLOW_LIST_MANAGER_ROLE(), owner));
        assertEq(strategy.getRoleAdmin(strategy.ALLOW_LIST_MANAGER_ROLE()), strategy.DEFAULT_ADMIN_ROLE());
        assertEq(strategy.getRoleAdmin(strategy.DEPOSIT_ROLE()), strategy.ALLOW_LIST_MANAGER_ROLE());
    }

    function test_Initialize_GrantsSupplyPauserWhenProvided() public {
        AaveStrategy fresh = AaveStrategy(payable(new ERC1967Proxy(address(strategyImpl), "")));
        address pauser = makeAddr("pauser");

        fresh.initialize(owner, pauser);

        assertTrue(fresh.hasRole(fresh.SUPPLY_PAUSE_ROLE(), pauser));
        assertEq(fresh.getRoleMemberCount(fresh.SUPPLY_PAUSE_ROLE()), 1);
    }

    /// @dev Factory passes address(0) for the pauser when no emergency committee is configured.
    function test_Initialize_SkipsSupplyPauserWhenZero() public {
        AaveStrategy fresh = AaveStrategy(payable(new ERC1967Proxy(address(strategyImpl), "")));

        fresh.initialize(owner, address(0));

        assertEq(fresh.getRoleMemberCount(fresh.SUPPLY_PAUSE_ROLE()), 0);
        assertEq(fresh.getRoleMemberCount(fresh.SUPPLY_RESUME_ROLE()), 0, "resume role is never granted on init");
    }
}
