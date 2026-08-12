// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";

import {ISymbioticVault} from "src/interfaces/symbiotic/ISymbioticVault.sol";
import {StrategyCallForwarderRegistry} from "src/strategy/StrategyCallForwarderRegistry.sol";
import {SymbioticStrategy} from "src/strategy/SymbioticStrategy.sol";

import {MockSymbioticVault} from "test/mocks/MockSymbioticVault.sol";
import {MockWstETH} from "test/mocks/MockWstETH.sol";

import {SetupSymbioticStrategy} from "./SetupSymbioticStrategy.sol";

contract SymbioticStrategyConstructorTest is SetupSymbioticStrategy {
    // =================================================================================
    // CONSTRUCTOR
    // =================================================================================

    function test_Constructor_StoresImmutables() public view {
        assertEq(strategy.STRATEGY_ID(), STRATEGY_ID);
        assertEq(strategy.STRATEGY_CALL_FORWARDER_IMPL(), forwarderImpl);
        assertEq(strategy.POOL(), address(pool));
        assertEq(address(strategy.SYMBIOTIC_VAULT()), address(symbioticVault));
        assertFalse(strategy.ALLOW_LIST_ENABLED());
    }

    /// @dev WSTETH is not passed in — it is read off the pool at construction time.
    function test_Constructor_DerivesWstethFromPool() public view {
        assertEq(address(strategy.WSTETH()), address(wsteth));
    }

    function test_Constructor_HonorsAllowListFlag() public {
        SymbioticStrategy gated = _deployStrategy(true);
        assertTrue(gated.ALLOW_LIST_ENABLED());
    }

    function test_Constructor_RevertWhenStrategyIdIsZero() public {
        vm.expectRevert(
            abi.encodeWithSelector(StrategyCallForwarderRegistry.CallForwarderZeroArgument.selector, "_strategyId")
        );
        new SymbioticStrategy(bytes32(0), forwarderImpl, address(pool), ISymbioticVault(address(symbioticVault)), false);
    }

    function test_Constructor_RevertWhenForwarderImplIsZero() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                StrategyCallForwarderRegistry.CallForwarderZeroArgument.selector, "_strategyCallForwarderImpl"
            )
        );
        new SymbioticStrategy(STRATEGY_ID, address(0), address(pool), ISymbioticVault(address(symbioticVault)), false);
    }

    function test_Constructor_RevertWhenPoolIsZero() public {
        vm.expectRevert(abi.encodeWithSelector(SymbioticStrategy.ZeroArgument.selector, "pool"));
        new SymbioticStrategy(STRATEGY_ID, forwarderImpl, address(0), ISymbioticVault(address(symbioticVault)), false);
    }

    function test_Constructor_RevertWhenVaultIsZero() public {
        vm.expectRevert(abi.encodeWithSelector(SymbioticStrategy.ZeroArgument.selector, "symbioticVault"));
        new SymbioticStrategy(STRATEGY_ID, forwarderImpl, address(pool), ISymbioticVault(address(0)), false);
    }

    /// @dev The cheap-but-critical guard: the vault must custody exactly the token the pool mints and
    /// burns against, or the whole supply/exit accounting is meaningless.
    function test_Constructor_RevertWhenCollateralMismatch() public {
        MockWstETH otherToken = new MockWstETH(address(steth));
        MockSymbioticVault wrongVault = new MockSymbioticVault(address(otherToken), EPOCH_DURATION);

        vm.expectRevert(SymbioticStrategy.CollateralMismatch.selector);
        new SymbioticStrategy(STRATEGY_ID, forwarderImpl, address(pool), ISymbioticVault(address(wrongVault)), false);
    }

    /// @dev The constructor pauses SUPPLY_FEATURE, but that write lands in the implementation's own
    /// storage; the proxy users actually call comes up unpaused. WITHDRAW_FEATURE is never paused at
    /// construction — an exit path must not default to blocked.
    function test_Constructor_PausesSupplyOnImplementationOnly() public view {
        assertTrue(strategyImpl.isFeaturePaused(strategyImpl.SUPPLY_FEATURE()), "impl supply should be paused");
        assertFalse(strategy.isFeaturePaused(strategy.SUPPLY_FEATURE()), "proxy supply should start unpaused");
        assertFalse(strategy.isFeaturePaused(strategy.WITHDRAW_FEATURE()), "withdraw should start unpaused");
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
        SymbioticStrategy fresh = SymbioticStrategy(payable(new ERC1967Proxy(address(strategyImpl), "")));

        vm.expectRevert(abi.encodeWithSelector(SymbioticStrategy.ZeroArgument.selector, "_admin"));
        fresh.initialize(address(0), owner);
    }

    function test_Initialize_GrantsAdminAndAllowListManager() public view {
        assertTrue(strategy.hasRole(strategy.DEFAULT_ADMIN_ROLE(), owner));
        assertTrue(strategy.hasRole(strategy.ALLOW_LIST_MANAGER_ROLE(), owner));
        assertEq(strategy.getRoleAdmin(strategy.ALLOW_LIST_MANAGER_ROLE()), strategy.DEFAULT_ADMIN_ROLE());
    }

    function test_Initialize_GrantsSupplyPauserWhenProvided() public {
        SymbioticStrategy fresh = SymbioticStrategy(payable(new ERC1967Proxy(address(strategyImpl), "")));
        address pauser = makeAddr("pauser");

        fresh.initialize(owner, pauser);

        assertTrue(fresh.hasRole(fresh.SUPPLY_PAUSE_ROLE(), pauser));
        assertEq(fresh.getRoleMemberCount(fresh.SUPPLY_PAUSE_ROLE()), 1);
    }

    /// @dev Factory passes address(0) for the pauser when no emergency committee is configured.
    function test_Initialize_SkipsSupplyPauserWhenZero() public {
        SymbioticStrategy fresh = SymbioticStrategy(payable(new ERC1967Proxy(address(strategyImpl), "")));

        fresh.initialize(owner, address(0));

        assertEq(fresh.getRoleMemberCount(fresh.SUPPLY_PAUSE_ROLE()), 0);
        assertEq(fresh.getRoleMemberCount(fresh.SUPPLY_RESUME_ROLE()), 0, "resume role is never granted on init");
    }
}
