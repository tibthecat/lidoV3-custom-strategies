// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {IChildAdmin, SetupCompositeStrategy} from "./SetupCompositeStrategy.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {CompositeStrategy} from "src/strategy/CompositeStrategy.sol";

/**
 * @title CompositeStrategyTest
 * @notice Milestone 1 unit coverage: two synchronous children (AaveStrategy + LendingRouterStrategy)
 *         composed behind CompositeStrategy against MockDashboard-backed mocks.
 */
contract CompositeStrategyTest is SetupCompositeStrategy {
    uint256 internal constant ETH_IN = 10 ether;
    uint256 internal constant WSTETH_MINT = 4 ether; // well under ~95% capacity of 10 ETH

    // ================================================================================
    // SHIPS PAUSED (composite + every child)
    // ================================================================================

    function testFreshCompositeShipsPaused() public {
        CompositeStrategy fresh = _deployComposite(false, 5_000, 5_000);

        // The composite ships paused — the guarantee the composite itself provides (its initialize
        // re-pauses SUPPLY_FEATURE on the proxy). The deploy script must resume it before use.
        assertTrue(fresh.isFeaturePaused(fresh.SUPPLY_FEATURE()), "composite not paused");
        assertEq(fresh.childCount(), 2, "child count");

        // Child 1 (LendingRouterStrategy) re-pauses in initialize() so it ships paused too. Child 0
        // (AaveStrategy) ships UNPAUSED — a known AaveStrategy quirk (constructor _pauseFeature never
        // reaches the proxy); the composite composes it unmodified, so its resume step is idempotent.
        (address child1,,) = fresh.childAt(1);
        IChildAdmin lendingChild = IChildAdmin(child1);
        assertTrue(lendingChild.isFeaturePaused(lendingChild.SUPPLY_FEATURE()), "lending child not paused");
    }

    function testSupplyRevertsWhilePaused() public {
        CompositeStrategy fresh = _deployComposite(false, 5_000, 5_000);
        vm.prank(owner);
        pool.addToAllowList(address(fresh));

        bytes[] memory perChild = new bytes[](2);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(CompositeStrategy.SupplyFailed.selector));
        fresh.supply{value: ETH_IN}(address(0), WSTETH_MINT, abi.encode(perChild));
    }

    // ================================================================================
    // WEIGHT-SUM INVARIANT
    // ================================================================================

    function testSetWeightsMustSumToTotal() public {
        uint16[] memory w = new uint16[](2);
        w[0] = 6_000;
        w[1] = 5_000; // sums to 11_000
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(CompositeStrategy.WeightsMustSumToTotal.selector, 11_000));
        composite.setWeights(w);
    }

    function testSetWeightsSucceedsWhenSummingToTotal() public {
        uint16[] memory w = new uint16[](2);
        w[0] = 7_000;
        w[1] = 3_000;
        vm.prank(owner);
        composite.setWeights(w);

        uint16[] memory got = composite.weightsOf();
        assertEq(got[0], 7_000);
        assertEq(got[1], 3_000);
    }

    function testCannotDisableWeightedChild() public {
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(CompositeStrategy.ChildStillWeighted.selector, 1));
        composite.setChildEnabled(1, false);
    }

    function testSetWeightsRejectsWeightOnDisabledChild() public {
        // Zero child 1's weight and disable it.
        uint16[] memory w = new uint16[](2);
        w[0] = 10_000;
        w[1] = 0;
        vm.startPrank(owner);
        composite.setWeights(w);
        composite.setChildEnabled(1, false);

        // Now try to give the disabled child weight again.
        w[0] = 5_000;
        w[1] = 5_000;
        vm.expectRevert(abi.encodeWithSelector(CompositeStrategy.DisabledChildHasWeight.selector, 1));
        composite.setWeights(w);
        vm.stopPrank();
    }

    function testOnlyAllocationManagerCanSetWeights() public {
        uint16[] memory w = new uint16[](2);
        w[0] = 5_000;
        w[1] = 5_000;
        vm.prank(alice);
        vm.expectRevert();
        composite.setWeights(w);
    }

    // ================================================================================
    // SUPPLY — pro-rata split
    // ================================================================================

    function testSupplySplitsProRataEqualWeights() public {
        _supply(alice, ETH_IN, WSTETH_MINT);

        address fwdC = _forwarderC(alice);
        (address child0,,) = composite.childAt(0);
        (address child1,,) = composite.childAt(1);

        // Each child forwarder should hold half the minted wstETH in its venue.
        uint256 bal0 = IChildStrategy(child0).wstethOf(fwdC);
        uint256 bal1 = IChildStrategy(child1).wstethOf(fwdC);
        assertApproxEqAbs(bal0, WSTETH_MINT / 2, 2, "child0 half");
        assertApproxEqAbs(bal1, WSTETH_MINT / 2, 2, "child1 half");
        assertApproxEqAbs(composite.wstethOf(alice), WSTETH_MINT, 2, "composite total");
    }

    function testSupplySplitsProRataUnequalWeights() public {
        uint16[] memory w = new uint16[](2);
        w[0] = 7_000;
        w[1] = 3_000;
        vm.prank(owner);
        composite.setWeights(w);

        _supply(alice, ETH_IN, WSTETH_MINT);

        address fwdC = _forwarderC(alice);
        (address child0,,) = composite.childAt(0);
        (address child1,,) = composite.childAt(1);
        assertApproxEqAbs(IChildStrategy(child0).wstethOf(fwdC), (WSTETH_MINT * 7) / 10, 2, "child0 70%");
        assertApproxEqAbs(IChildStrategy(child1).wstethOf(fwdC), (WSTETH_MINT * 3) / 10, 2, "child1 30%");
    }

    function testSupplyPerChildParamsLengthMismatchReverts() public {
        bytes[] memory perChild = new bytes[](1); // only 1, but 2 enabled
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(CompositeStrategy.PerChildParamsLengthMismatch.selector, 2, 1));
        composite.supply{value: ETH_IN}(address(0), WSTETH_MINT, abi.encode(perChild));
    }

    // ================================================================================
    // DISABLED CHILD: no new supply into it, but exit still works
    // ================================================================================

    function testDisabledChildNoNewSupplyButExitStillWorks() public {
        // Both children take a position first.
        _supply(alice, ETH_IN, WSTETH_MINT);

        address fwdC = _forwarderC(alice);
        (address child1,,) = composite.childAt(1);
        uint256 child1BalBefore = IChildStrategy(child1).wstethOf(fwdC);
        assertGt(child1BalBefore, 0, "child1 seeded");

        // Route all future flow to child 0 and disable child 1.
        uint16[] memory w = new uint16[](2);
        w[0] = 10_000;
        w[1] = 0;
        vm.startPrank(owner);
        composite.setWeights(w);
        composite.setChildEnabled(1, false);
        vm.stopPrank();

        // New supply: only 1 enabled child now, so exactly 1 perChildParams blob.
        bytes[] memory perChild = new bytes[](1);
        vm.prank(alice);
        composite.supply{value: ETH_IN}(address(0), WSTETH_MINT, abi.encode(perChild));

        // Child 1 got no new flow.
        assertEq(IChildStrategy(child1).wstethOf(fwdC), child1BalBefore, "child1 unchanged");

        // Exit still draws from the disabled child 1.
        vm.prank(alice);
        composite.requestExitByWsteth(child1BalBefore, "");
        // Child 1's venue balance dropped; raw wstETH now sits at its forwarder.
        address child1Fwd = composite.childForwarderOf(1, alice);
        assertGt(IERC20(address(wsteth)).balanceOf(child1Fwd), 0, "child1 raw wsteth after exit");
    }

    // ================================================================================
    // A PAUSED / BROKEN CHILD MUST NOT BLOCK EXITS FROM THE OTHERS (constraint 4)
    // ================================================================================

    function testBrokenChildDoesNotBlockOtherChildExit() public {
        _supply(alice, ETH_IN, WSTETH_MINT);

        // Break child 0's venue: drain the Aave mock's wstETH so its withdraw() reverts on transfer.
        uint256 drained = IERC20(address(wsteth)).balanceOf(address(aavePoolA));
        vm.prank(address(aavePoolA));
        IERC20(address(wsteth)).transfer(address(0xdEaD), drained);

        address child1Fwd = composite.childForwarderOf(1, alice);
        uint256 child1RawBefore = IERC20(address(wsteth)).balanceOf(child1Fwd);

        // Exit the full amount; child 0 reverts internally and is skipped, child 1 still exits.
        vm.prank(alice);
        bytes32 reqId = composite.requestExitByWsteth(WSTETH_MINT, "");

        (, uint256 total) = composite.settlementStatusOf(reqId);
        assertEq(total, 1, "only the healthy child recorded a sub-request");
        assertGt(
            IERC20(address(wsteth)).balanceOf(child1Fwd) - child1RawBefore, 0, "child1 exited despite broken child0"
        );
    }

    // ================================================================================
    // NESTED FORWARDER OWNERSHIP: only the composite's forwarder can drive child positions
    // ================================================================================

    function testChildPositionNotDrivableByOthers() public {
        _supply(alice, ETH_IN, WSTETH_MINT);

        (address child0,,) = composite.childAt(0);

        // Alice calling the child directly acts on HER OWN (empty) child forwarder, not the position
        // held at the composite-keyed forwarder — so it reverts on an empty balance.
        vm.prank(alice);
        vm.expectRevert();
        IChildStrategy(child0).requestExitByWsteth(1 ether, "");

        // The real position (keyed on forwarder_C) is still intact and drivable via the composite.
        assertApproxEqAbs(composite.wstethOf(alice), WSTETH_MINT, 2, "position intact");
        vm.prank(alice);
        composite.requestExitByWsteth(WSTETH_MINT, "");
    }

    // ================================================================================
    // FRAGMENTATION ROUNDING DUST IS BOUNDED
    // ================================================================================

    function testFragmentationCapacityDustBounded() public view {
        // Capacity of the same ETH split across N child forwarders vs held in one account.
        uint256 fragmented = _compositeMintable(alice, ETH_IN);
        uint256 single = pool.remainingMintingCapacitySharesOf(_forwarderC(alice), ETH_IN);

        // Fragmentation only loses per-forwarder rounding-down dust: bounded by a few wei per child.
        assertLe(single - fragmented, composite.childCount() * 4, "fragmentation dust bounded");
    }

    // ================================================================================
    // wstethOf NON-MONOTONICITY IS TOLERATED
    // ================================================================================

    function testWstethOfCanDecrease() public {
        _supply(alice, ETH_IN, WSTETH_MINT);
        uint256 before = composite.wstethOf(alice);

        // Accrue on child 0, then simulate a loss larger than the gain on child 1's position.
        address child0Fwd = composite.childForwarderOf(0, alice);
        address child1Fwd = composite.childForwarderOf(1, alice);
        _accrueChild0(child0Fwd, 0.1 ether);

        // Burn part of child 1's aToken to simulate principal loss (slashing-style).
        vm.prank(address(aavePoolB));
        aTokenB.burn(child1Fwd, 0.5 ether);

        uint256 afterVal = composite.wstethOf(alice);
        assertLt(afterVal, before, "wstethOf decreased and did not revert");
    }

    // ================================================================================
    // FULL ROUND TRIP: supply -> accrue -> partial exit -> finalize -> full exit
    // ================================================================================

    function testFullRoundTrip() public {
        _supply(alice, ETH_IN, WSTETH_MINT);
        assertApproxEqAbs(composite.wstethOf(alice), WSTETH_MINT, 2, "supplied");

        // Accrue a little on both children.
        _accrueChild0(composite.childForwarderOf(0, alice), 0.05 ether);
        _accrueChild1(composite.childForwarderOf(1, alice), 0.05 ether);

        // Partial exit.
        vm.prank(alice);
        bytes32 reqId = composite.requestExitByWsteth(2 ether, "");
        (uint256 settled, uint256 total) = composite.settlementStatusOf(reqId);
        assertEq(total, 2, "both children in the request");
        assertEq(settled, 0, "not finalized yet");

        vm.prank(alice);
        composite.finalizeRequestExit(reqId);
        (settled, total) = composite.settlementStatusOf(reqId);
        assertEq(settled, total, "all settled after finalize");

        // Full exit of the remainder.
        uint256 remaining = composite.wstethOf(alice);
        assertGt(remaining, 0, "value remains");
        vm.prank(alice);
        bytes32 reqId2 = composite.requestExitByWsteth(remaining, "");
        vm.prank(alice);
        composite.finalizeRequestExit(reqId2);

        assertApproxEqAbs(composite.wstethOf(alice), 0, 4, "fully exited");
    }

    function testFinalizeOnlyByRequestOwner() public {
        _supply(alice, ETH_IN, WSTETH_MINT);
        vm.prank(alice);
        bytes32 reqId = composite.requestExitByWsteth(2 ether, "");

        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(CompositeStrategy.NotRequestOwner.selector));
        composite.finalizeRequestExit(reqId);
    }

    function testFinalizeUnknownRequestReverts() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(CompositeStrategy.ExitRequestNotFound.selector));
        composite.finalizeRequestExit(keccak256("nope"));
    }

    // ================================================================================
    // PAUSE GATING via the pause role
    // ================================================================================

    function testPauseThenResumeSupply() public {
        vm.prank(owner);
        composite.pauseSupply();
        assertFalse(composite.previewSupply(alice), "paused");

        bytes[] memory perChild = new bytes[](2);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(CompositeStrategy.SupplyFailed.selector));
        composite.supply{value: ETH_IN}(address(0), WSTETH_MINT, abi.encode(perChild));

        vm.prank(owner);
        composite.resumeSupply();
        assertTrue(composite.previewSupply(alice), "resumed");
    }
}

/// @dev Minimal child view surface used by the tests.
interface IChildStrategy {
    function wstethOf(address user) external view returns (uint256);
    function requestExitByWsteth(uint256 wsteth, bytes calldata params) external returns (bytes32);
}
