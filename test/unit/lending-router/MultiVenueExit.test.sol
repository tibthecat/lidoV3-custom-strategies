// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {LendingRouterStrategy} from "src/strategy/LendingRouterStrategy.sol";

import {SetupLendingRouter} from "./SetupLendingRouter.sol";

contract LendingRouterMultiVenueExitTest is SetupLendingRouter {
    function test_WstethOf_SumsAcrossVenues() public {
        uint256 a = _supplyToVenue(alice, 1 ether, VENUE_AAVE);
        uint256 m = _supplyToVenue(alice, 1 ether, VENUE_MORPHO);

        assertEq(strategy.venueBalanceOf(alice, VENUE_AAVE), a);
        assertEq(strategy.venueBalanceOf(alice, VENUE_MORPHO), m);
        assertEq(strategy.wstethOf(alice), a + m);
        assertEq(strategy.activeVenuesOf(alice), (uint256(1) << VENUE_AAVE) | (uint256(1) << VENUE_MORPHO));
    }

    function test_WstethOf_ReflectsUnequalAccrual() public {
        uint256 a = _supplyToVenue(alice, 1 ether, VENUE_AAVE);
        uint256 m = _supplyToVenue(alice, 1 ether, VENUE_MORPHO);

        // Aave position accrues interest; Morpho stays flat.
        uint256 accrued = 0.3 ether;
        _accrueAave(_forwarderOf(alice), accrued);

        assertEq(strategy.venueBalanceOf(alice, VENUE_AAVE), a + accrued);
        assertEq(strategy.wstethOf(alice), a + m + accrued);
    }

    function test_Exit_PartialAcrossTwoVenues() public {
        uint256 a = _supplyToVenue(alice, 1 ether, VENUE_AAVE);
        uint256 m = _supplyToVenue(alice, 1 ether, VENUE_MORPHO);

        // Draw all of Aave plus part of Morpho (default draw order = active venues ascending: [0,1]).
        uint256 part = m / 2;
        uint256 exitAmount = a + part;

        vm.prank(alice);
        strategy.requestExitByWsteth(exitAmount, "");

        assertEq(strategy.venueBalanceOf(alice, VENUE_AAVE), 0, "aave drained first");
        assertEq(strategy.venueBalanceOf(alice, VENUE_MORPHO), m - part, "morpho partially drawn");
        assertEq(wsteth.balanceOf(_forwarderOf(alice)), exitAmount, "raw wstETH back at forwarder");
        // Aave fully drawn => unmarked; Morpho still active.
        assertEq(strategy.activeVenuesOf(alice), uint256(1) << VENUE_MORPHO);
    }

    function test_Exit_ExplicitDrawOrder() public {
        uint256 a = _supplyToVenue(alice, 1 ether, VENUE_AAVE);
        _supplyToVenue(alice, 1 ether, VENUE_MORPHO);

        // Draw Morpho first, explicitly.
        uint16[] memory order = new uint16[](2);
        order[0] = VENUE_MORPHO;
        order[1] = VENUE_AAVE;

        vm.prank(alice);
        strategy.requestExitByWsteth(a, abi.encode(order));

        // Only Morpho was needed to satisfy the amount; Aave untouched.
        assertEq(strategy.venueBalanceOf(alice, VENUE_AAVE), a);
    }

    function test_Exit_FromDisabledVenueStillWorks() public {
        uint256 a = _supplyToVenue(alice, 1 ether, VENUE_AAVE);

        vm.prank(owner);
        strategy.setVenueEnabled(VENUE_AAVE, false);

        vm.prank(alice);
        strategy.requestExitByWsteth(a, "");

        assertEq(strategy.venueBalanceOf(alice, VENUE_AAVE), 0);
        assertEq(wsteth.balanceOf(_forwarderOf(alice)), a);
    }

    function test_Exit_RevertWhenInsufficientBalance() public {
        uint256 a = _supplyToVenue(alice, 1 ether, VENUE_AAVE);

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(LendingRouterStrategy.InsufficientVenueBalance.selector, 1));
        strategy.requestExitByWsteth(a + 1, "");
    }

    function test_Exit_FinalizeTwiceReverts() public {
        uint256 a = _supplyToVenue(alice, 1 ether, VENUE_AAVE);

        vm.prank(alice);
        bytes32 requestId = strategy.requestExitByWsteth(a, "");

        vm.prank(alice);
        strategy.finalizeRequestExit(requestId);

        vm.prank(alice);
        vm.expectRevert(LendingRouterStrategy.ExitAlreadyFinalized.selector);
        strategy.finalizeRequestExit(requestId);
    }

    function test_Exit_FinalizeByNonOwnerReverts() public {
        uint256 a = _supplyToVenue(alice, 1 ether, VENUE_AAVE);

        vm.prank(alice);
        bytes32 requestId = strategy.requestExitByWsteth(a, "");

        vm.prank(bob);
        vm.expectRevert(LendingRouterStrategy.NotRequestOwner.selector);
        strategy.finalizeRequestExit(requestId);
    }

    function test_BurnWsteth_ReducesMintedDebt() public {
        uint256 a = _supplyToVenue(alice, 1 ether, VENUE_AAVE);
        assertEq(strategy.mintedStethSharesOf(alice), a);

        vm.prank(alice);
        strategy.requestExitByWsteth(a, "");

        vm.prank(alice);
        strategy.burnWsteth(a);

        assertEq(strategy.mintedStethSharesOf(alice), 0, "debt fully repaid");
        assertEq(wsteth.balanceOf(_forwarderOf(alice)), 0);
    }
}
