// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

import {LendingRouterStrategy} from "src/strategy/LendingRouterStrategy.sol";
import {AaveVenueAdapter} from "src/strategy/adapters/AaveVenueAdapter.sol";

import {SetupLendingRouter} from "./SetupLendingRouter.sol";

contract LendingRouterConstructorTest is SetupLendingRouter {
    function test_Initialize_SeedsVenues() public view {
        assertEq(strategy.adapterOf(VENUE_AAVE), address(aaveAdapter));
        assertEq(strategy.adapterOf(VENUE_MORPHO), address(morphoAdapter));
        assertTrue(strategy.isVenueEnabled(VENUE_AAVE));
        assertTrue(strategy.isVenueEnabled(VENUE_MORPHO));
        assertEq(strategy.defaultVenueId(), VENUE_AAVE);
    }

    function test_Initialize_ShipsPaused() public {
        LendingRouterStrategy raw = _deployStrategyRaw(false);
        assertTrue(raw.isFeaturePaused(raw.SUPPLY_FEATURE()), "strategy must ship paused");
        assertFalse(raw.previewSupply(alice));
    }

    function test_Initialize_GrantsAdminAndPauser() public {
        LendingRouterStrategy raw = _deployStrategyRaw(false);
        assertTrue(raw.hasRole(raw.DEFAULT_ADMIN_ROLE(), owner));
        assertTrue(raw.hasRole(raw.SUPPLY_PAUSE_ROLE(), owner));
    }

    function test_Constructor_RevertOnZeroPool() public {
        address[] memory adapters = new address[](1);
        adapters[0] = address(aaveAdapter);
        vm.expectRevert(abi.encodeWithSelector(LendingRouterStrategy.ZeroArgument.selector, "pool"));
        new LendingRouterStrategy(STRATEGY_ID, forwarderImpl, address(0), adapters, VENUE_AAVE, false);
    }

    function test_Constructor_RevertOnTooManyInitialVenues() public {
        address[] memory adapters = new address[](9);
        for (uint256 i = 0; i < 9; ++i) {
            adapters[i] = address(aaveAdapter);
        }
        vm.expectRevert(abi.encodeWithSelector(LendingRouterStrategy.TooManyInitialVenues.selector, 9));
        new LendingRouterStrategy(STRATEGY_ID, forwarderImpl, address(pool), adapters, VENUE_AAVE, false);
    }

    /// @dev A venue whose adapter reports a non-WSTETH asset must be rejected at seed time.
    function test_Initialize_RevertOnAssetMismatch() public {
        AaveVenueAdapter badAsset = new AaveVenueAdapter(address(steth), address(aavePool), address(aToken));
        address[] memory adapters = new address[](1);
        adapters[0] = address(badAsset);

        LendingRouterStrategy impl =
            new LendingRouterStrategy(STRATEGY_ID, forwarderImpl, address(pool), adapters, VENUE_AAVE, false);
        LendingRouterStrategy proxied = LendingRouterStrategy(payable(new ERC1967Proxy(address(impl), "")));

        vm.expectRevert(
            abi.encodeWithSelector(LendingRouterStrategy.AdapterAssetMismatch.selector, address(badAsset), address(steth))
        );
        proxied.initialize(owner, owner);
    }
}
