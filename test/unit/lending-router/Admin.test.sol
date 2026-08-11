// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {LendingRouterStrategy} from "src/strategy/LendingRouterStrategy.sol";
import {AaveVenueAdapter} from "src/strategy/adapters/AaveVenueAdapter.sol";

import {SetupLendingRouter} from "./SetupLendingRouter.sol";

contract LendingRouterAdminTest is SetupLendingRouter {
    uint16 internal constant NEW_VENUE = 5;

    // ---- addVenue ----

    function test_AddVenue_RegistersAndEnables() public {
        AaveVenueAdapter extra = new AaveVenueAdapter(address(wsteth), address(aavePool), address(aToken));
        vm.prank(owner);
        strategy.addVenue(NEW_VENUE, address(extra));

        assertEq(strategy.adapterOf(NEW_VENUE), address(extra));
        assertTrue(strategy.isVenueEnabled(NEW_VENUE));
    }

    function test_AddVenue_AlreadyConfiguredReverts() public {
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(LendingRouterStrategy.VenueAlreadyConfigured.selector, VENUE_AAVE));
        strategy.addVenue(VENUE_AAVE, address(aaveAdapter));
    }

    function test_AddVenue_AssetMismatchReverts() public {
        AaveVenueAdapter badAsset = new AaveVenueAdapter(address(steth), address(aavePool), address(aToken));
        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(LendingRouterStrategy.AdapterAssetMismatch.selector, address(badAsset), address(steth))
        );
        strategy.addVenue(NEW_VENUE, address(badAsset));
    }

    function test_AddVenue_RequiresVenueManager() public {
        AaveVenueAdapter extra = new AaveVenueAdapter(address(wsteth), address(aavePool), address(aToken));
        vm.prank(bob);
        vm.expectRevert();
        strategy.addVenue(NEW_VENUE, address(extra));
    }

    // ---- setVenueEnabled ----

    function test_SetVenueEnabled_Toggles() public {
        vm.prank(owner);
        strategy.setVenueEnabled(VENUE_AAVE, false);
        assertFalse(strategy.isVenueEnabled(VENUE_AAVE));

        vm.prank(owner);
        strategy.setVenueEnabled(VENUE_AAVE, true);
        assertTrue(strategy.isVenueEnabled(VENUE_AAVE));
    }

    function test_SetVenueEnabled_UnconfiguredReverts() public {
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(LendingRouterStrategy.VenueNotConfigured.selector, uint16(9)));
        strategy.setVenueEnabled(9, true);
    }

    function test_SetVenueEnabled_RequiresVenueManager() public {
        vm.prank(bob);
        vm.expectRevert();
        strategy.setVenueEnabled(VENUE_AAVE, false);
    }

    // ---- default venue ----

    function test_SetDefaultVenueId() public {
        vm.prank(owner);
        strategy.setDefaultVenueId(VENUE_MORPHO);
        assertEq(strategy.defaultVenueId(), VENUE_MORPHO);
    }

    function test_SetDefaultVenueId_MustBeEnabled() public {
        vm.prank(owner);
        strategy.setVenueEnabled(VENUE_MORPHO, false);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(LendingRouterStrategy.VenueNotEnabled.selector, VENUE_MORPHO));
        strategy.setDefaultVenueId(VENUE_MORPHO);
    }

    // ---- rebalance params ----

    function test_SetMinRebalanceInterval_RequiresVenueManager() public {
        vm.prank(bob);
        vm.expectRevert();
        strategy.setMinRebalanceInterval(1 hours);
    }

    function test_SetRebalanceToleranceBps_TooHighReverts() public {
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(LendingRouterStrategy.ToleranceTooHigh.selector, uint256(10_001)));
        strategy.setRebalanceToleranceBps(10_001);
    }

    // ---- pause / resume ----

    function test_PauseSupply_BlocksSupply() public {
        vm.prank(owner);
        strategy.pauseSupply();

        assertFalse(strategy.previewSupply(alice));
        vm.prank(alice);
        vm.expectRevert(LendingRouterStrategy.SupplyFailed.selector);
        strategy.supply{value: 1 ether}(address(0), 0, "");
    }

    function test_ResumeSupply_Reenables() public {
        vm.startPrank(owner);
        strategy.pauseSupply();
        strategy.resumeSupply();
        vm.stopPrank();

        assertTrue(strategy.previewSupply(alice));
    }

    function test_PauseSupply_RequiresRole() public {
        vm.prank(bob);
        vm.expectRevert();
        strategy.pauseSupply();
    }

    function test_ResumeSupply_RequiresRole() public {
        vm.prank(owner);
        strategy.pauseSupply();

        vm.prank(bob);
        vm.expectRevert();
        strategy.resumeSupply();
    }
}
