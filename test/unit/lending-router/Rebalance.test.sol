// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {LendingRouterStrategy} from "src/strategy/LendingRouterStrategy.sol";

import {SetupLendingRouter} from "./SetupLendingRouter.sol";
import {SinkVenueAdapter, MalformedVenueAdapter} from "./LendingRouterTestAdapters.sol";

contract LendingRouterRebalanceTest is SetupLendingRouter {
    uint16 internal constant VENUE_SINK = 2;
    uint16 internal constant VENUE_MALFORMED = 3;

    function _addSink() internal returns (uint256) {
        SinkVenueAdapter sink = new SinkVenueAdapter(address(wsteth));
        vm.prank(owner);
        strategy.addVenue(VENUE_SINK, address(sink));
        return 0;
    }

    // ---- happy paths ----

    function test_Rebalance_SelfRequiresNoRole() public {
        uint256 a = _supplyToVenue(alice, 1 ether, VENUE_AAVE);

        vm.prank(alice);
        strategy.rebalance(alice, VENUE_AAVE, VENUE_MORPHO, a);

        assertEq(strategy.venueBalanceOf(alice, VENUE_AAVE), 0);
        assertEq(strategy.venueBalanceOf(alice, VENUE_MORPHO), a);
        assertEq(strategy.wstethOf(alice), a, "total value preserved");
        assertEq(strategy.activeVenuesOf(alice), uint256(1) << VENUE_MORPHO, "source venue unmarked");
    }

    function test_Rebalance_ByKeeper() public {
        uint256 a = _supplyToVenue(alice, 1 ether, VENUE_AAVE);

        vm.prank(keeper);
        strategy.rebalance(alice, VENUE_AAVE, VENUE_MORPHO, a);

        assertEq(strategy.venueBalanceOf(alice, VENUE_MORPHO), a);
    }

    function test_Rebalance_ByUnauthorizedReverts() public {
        uint256 a = _supplyToVenue(alice, 1 ether, VENUE_AAVE);

        vm.prank(bob); // bob lacks REBALANCE_ROLE and is not alice
        vm.expectRevert(); // AccessControlUnauthorizedAccount
        strategy.rebalance(alice, VENUE_AAVE, VENUE_MORPHO, a);
    }

    function test_RebalanceBatch_MovesAllUsers() public {
        uint256 a = _supplyToVenue(alice, 1 ether, VENUE_AAVE);
        uint256 b = _supplyToVenue(bob, 2 ether, VENUE_AAVE);

        address[] memory users = new address[](2);
        users[0] = alice;
        users[1] = bob;

        vm.prank(keeper);
        strategy.rebalanceBatch(users, VENUE_AAVE, VENUE_MORPHO);

        assertEq(strategy.venueBalanceOf(alice, VENUE_MORPHO), a);
        assertEq(strategy.venueBalanceOf(bob, VENUE_MORPHO), b);
        assertEq(strategy.venueBalanceOf(alice, VENUE_AAVE), 0);
        assertEq(strategy.venueBalanceOf(bob, VENUE_AAVE), 0);
    }

    function test_RebalanceBatch_RequiresRole() public {
        address[] memory users = new address[](1);
        users[0] = alice;
        vm.prank(bob);
        vm.expectRevert();
        strategy.rebalanceBatch(users, VENUE_AAVE, VENUE_MORPHO);
    }

    // ---- guards ----

    function test_Rebalance_SameVenueReverts() public {
        uint256 a = _supplyToVenue(alice, 1 ether, VENUE_AAVE);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(LendingRouterStrategy.SameVenue.selector, VENUE_AAVE));
        strategy.rebalance(alice, VENUE_AAVE, VENUE_AAVE, a);
    }

    function test_Rebalance_IntoDisabledVenueReverts() public {
        uint256 a = _supplyToVenue(alice, 1 ether, VENUE_AAVE);
        vm.prank(owner);
        strategy.setVenueEnabled(VENUE_MORPHO, false);

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(LendingRouterStrategy.VenueNotEnabled.selector, VENUE_MORPHO));
        strategy.rebalance(alice, VENUE_AAVE, VENUE_MORPHO, a);
    }

    function test_Rebalance_OutOfDisabledVenueWorks() public {
        uint256 a = _supplyToVenue(alice, 1 ether, VENUE_AAVE);
        vm.prank(owner);
        strategy.setVenueEnabled(VENUE_AAVE, false);

        vm.prank(alice);
        strategy.rebalance(alice, VENUE_AAVE, VENUE_MORPHO, a);
        assertEq(strategy.venueBalanceOf(alice, VENUE_MORPHO), a);
    }

    // ---- value-loss post-condition ----

    function test_Rebalance_ValueLossReverts() public {
        _addSink();
        uint256 a = _supplyToVenue(alice, 1 ether, VENUE_AAVE);

        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(LendingRouterStrategy.RebalanceValueLoss.selector, a, 0));
        strategy.rebalance(alice, VENUE_AAVE, VENUE_SINK, a);
    }

    function test_Rebalance_ToleranceAllowsLoss() public {
        _addSink();
        vm.prank(owner);
        strategy.setRebalanceToleranceBps(10_000); // allow up to 100% loss

        uint256 a = _supplyToVenue(alice, 1 ether, VENUE_AAVE);

        vm.prank(keeper);
        strategy.rebalance(alice, VENUE_AAVE, VENUE_SINK, a);
        assertEq(strategy.wstethOf(alice), 0, "loss tolerated");
    }

    function test_Rebalance_MalformedAdapterReverts() public {
        MalformedVenueAdapter bad = new MalformedVenueAdapter(address(wsteth));
        vm.prank(owner);
        strategy.addVenue(VENUE_MALFORMED, address(bad));

        uint256 a = _supplyToVenue(alice, 1 ether, VENUE_AAVE);

        vm.prank(keeper);
        vm.expectRevert(); // forwarder call to bad selector reverts — not a silent no-op
        strategy.rebalance(alice, VENUE_AAVE, VENUE_MALFORMED, a);
    }

    // ---- keeper cooldown ----

    function test_Rebalance_KeeperCooldownEnforced() public {
        vm.prank(owner);
        strategy.setMinRebalanceInterval(1 hours);

        vm.warp(1000);
        uint256 a = _supplyToVenue(alice, 1 ether, VENUE_AAVE);

        uint256 t0 = block.timestamp;
        vm.prank(keeper);
        strategy.rebalance(alice, VENUE_AAVE, VENUE_MORPHO, a);

        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(LendingRouterStrategy.RebalanceCooldown.selector, alice, t0 + 1 hours));
        strategy.rebalance(alice, VENUE_MORPHO, VENUE_AAVE, a);

        vm.warp(t0 + 1 hours);
        vm.prank(keeper);
        strategy.rebalance(alice, VENUE_MORPHO, VENUE_AAVE, a);
        assertEq(strategy.venueBalanceOf(alice, VENUE_AAVE), a);
    }

    function test_Rebalance_SelfExemptFromCooldown() public {
        vm.prank(owner);
        strategy.setMinRebalanceInterval(1 hours);

        uint256 a = _supplyToVenue(alice, 1 ether, VENUE_AAVE);

        vm.startPrank(alice);
        strategy.rebalance(alice, VENUE_AAVE, VENUE_MORPHO, a);
        strategy.rebalance(alice, VENUE_MORPHO, VENUE_AAVE, a); // no cooldown for self
        vm.stopPrank();

        assertEq(strategy.venueBalanceOf(alice, VENUE_AAVE), a);
    }
}
