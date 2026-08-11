// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {LendingRouterStrategy} from "src/strategy/LendingRouterStrategy.sol";

import {SetupLendingRouter} from "./SetupLendingRouter.sol";

contract LendingRouterSupplyTest is SetupLendingRouter {
    function test_Supply_DefaultVenue_GoesToAave() public {
        uint256 depositAmount = 1 ether;
        uint256 wstethToMint = _mintableFor(alice, depositAmount);

        vm.prank(alice);
        strategy.supply{value: depositAmount}(address(0), wstethToMint, "");

        assertEq(strategy.venueBalanceOf(alice, VENUE_AAVE), wstethToMint, "default venue is Aave");
        assertEq(strategy.venueBalanceOf(alice, VENUE_MORPHO), 0);
        assertEq(strategy.wstethOf(alice), wstethToMint);
        assertEq(aToken.balanceOf(_forwarderOf(alice)), wstethToMint);
        assertEq(wsteth.balanceOf(_forwarderOf(alice)), 0, "all wstETH supplied to venue");
    }

    function test_Supply_ExplicitVenue_GoesToMorpho() public {
        uint256 minted = _supplyToVenue(alice, 1 ether, VENUE_MORPHO);

        assertEq(strategy.venueBalanceOf(alice, VENUE_MORPHO), minted);
        assertEq(strategy.venueBalanceOf(alice, VENUE_AAVE), 0);
        assertEq(wsteth.balanceOf(address(morpho)), minted, "morpho holds the supplied wstETH");
    }

    function test_Supply_MarksVenueActive() public {
        _supplyToVenue(alice, 1 ether, VENUE_MORPHO);
        assertEq(strategy.activeVenuesOf(alice), uint256(1) << VENUE_MORPHO);
    }

    function test_Supply_EthOnly_DoesNotMarkVenue() public {
        vm.prank(alice);
        uint256 stv = strategy.supply{value: 1 ether}(address(0), 0, "");
        assertGt(stv, 0);
        assertEq(strategy.activeVenuesOf(alice), 0, "no venue touched when nothing minted");
    }

    function test_Supply_RevertIntoDisabledVenue() public {
        vm.prank(owner);
        strategy.setVenueEnabled(VENUE_MORPHO, false);

        uint256 mintable = _mintableFor(alice, 1 ether);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(LendingRouterStrategy.VenueNotEnabled.selector, VENUE_MORPHO));
        strategy.supply{value: 1 ether}(address(0), mintable, abi.encode(VENUE_MORPHO));
    }

    function test_Supply_RevertIntoUnconfiguredVenue() public {
        uint256 mintable = _mintableFor(alice, 1 ether);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(LendingRouterStrategy.VenueNotConfigured.selector, uint16(7)));
        strategy.supply{value: 1 ether}(address(0), mintable, abi.encode(uint16(7)));
    }

    function test_Supply_RevertWhenNothingSupplied() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(LendingRouterStrategy.ZeroArgument.selector, "msg.value and wstethToMint"));
        strategy.supply(address(0), 0, "");
    }

    // ---- allowlist gating ----

    function test_Supply_RevertWhenNotAllowListed() public {
        LendingRouterStrategy gated = _deployStrategy(true);

        vm.prank(alice);
        vm.expectRevert(LendingRouterStrategy.SupplyFailed.selector);
        gated.supply{value: 1 ether}(address(0), 0, "");
    }

    function test_Supply_SucceedsOnceAllowListed() public {
        LendingRouterStrategy gated = _deployStrategy(true);

        vm.prank(owner);
        gated.addToAllowList(alice);

        vm.prank(alice);
        uint256 stv = gated.supply{value: 1 ether}(address(0), 0, "");
        assertGt(stv, 0);
    }
}
