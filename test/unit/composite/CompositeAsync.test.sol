// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {SetupCompositeAsync} from "./SetupCompositeAsync.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ICompositeChild} from "src/interfaces/ICompositeChild.sol";
import {CompositeStrategy} from "src/strategy/CompositeStrategy.sol";
import {SymbioticStrategy} from "src/strategy/SymbioticStrategy.sol";

/**
 * @title CompositeAsyncTest
 * @notice Milestone 2 coverage: a synchronous child (AaveStrategy) composed with an epoch-bounded async
 *         child (SymbioticStrategy). Exercises the partial-settlement state machine — the sync leg of an
 *         exit settles immediately while the epoch leg is claimable only after its vault epoch elapses.
 */
contract CompositeAsyncTest is SetupCompositeAsync {
    uint256 internal constant ETH_IN = 10 ether;
    uint256 internal constant WSTETH_MINT = 4 ether;

    function _child0() internal view returns (address a) {
        (a,,) = composite.childAt(0);
    }

    function _child1() internal view returns (address a) {
        (a,,) = composite.childAt(1);
    }

    // ================================================================================
    // EXIT MODELS
    // ================================================================================

    function testChildExitModels() public view {
        assertEq(uint256(ICompositeChild(_child0()).exitModel()), uint256(ICompositeChild.ExitModel.Sync), "aave sync");
        assertEq(
            uint256(ICompositeChild(_child1()).exitModel()), uint256(ICompositeChild.ExitModel.Epoch), "symbiotic epoch"
        );
    }

    // ================================================================================
    // SUPPLY across a sync + epoch child
    // ================================================================================

    function testSupplySplitsAcrossSyncAndEpochChild() public {
        _supply(alice, ETH_IN, WSTETH_MINT);
        address fwdC = _forwarderC(alice);

        uint256 bal0 = ICompositeChild(_child0()).previewRedeemWsteth(fwdC);
        uint256 bal1 = ICompositeChild(_child1()).previewRedeemWsteth(fwdC);
        assertApproxEqAbs(bal0, WSTETH_MINT / 2, 2, "aave half");
        assertApproxEqAbs(bal1, WSTETH_MINT / 2, 2, "symbiotic half");
        assertApproxEqAbs(composite.wstethOf(alice), WSTETH_MINT, 2, "total");
    }

    // ================================================================================
    // PARTIAL SETTLEMENT — the core M2 behavior
    // ================================================================================

    function testPartialSettlementSyncReadyEpochNot() public {
        _supply(alice, ETH_IN, WSTETH_MINT);
        uint256 total = composite.wstethOf(alice);

        vm.prank(alice);
        bytes32 reqId = composite.requestExitByWsteth(total, "");

        // Both children recorded a sub-request; neither settled yet.
        (uint256 settled, uint256 subTotal) = composite.settlementStatusOf(reqId);
        assertEq(subTotal, 2, "both children queued");
        assertEq(settled, 0, "none settled");

        // Finalize BEFORE the Symbiotic epoch elapses: the Aave leg settles, the Symbiotic leg is not
        // claimable yet, and finalize must NOT revert.
        vm.prank(alice);
        composite.finalizeRequestExit(reqId);
        (settled, subTotal) = composite.settlementStatusOf(reqId);
        assertEq(settled, 1, "only the sync child settled");
        assertEq(subTotal, 2, "epoch child still pending");

        // Aave leg already paid out to its forwarder; Symbiotic leg has not.
        address aaveFwd = composite.childForwarderOf(0, alice);
        address symbioticFwd = composite.childForwarderOf(1, alice);
        assertApproxEqAbs(IERC20(address(wsteth)).balanceOf(aaveFwd), total / 2, 3, "aave raw paid");
        assertEq(IERC20(address(wsteth)).balanceOf(symbioticFwd), 0, "symbiotic not yet claimed");

        // Advance past the withdrawal epoch, then finalize again: the epoch leg settles now.
        _advanceEpochs(2);
        vm.prank(alice);
        composite.finalizeRequestExit(reqId);
        (settled, subTotal) = composite.settlementStatusOf(reqId);
        assertEq(settled, subTotal, "all settled after epoch elapses");
        assertApproxEqAbs(IERC20(address(wsteth)).balanceOf(symbioticFwd), total / 2, 3, "symbiotic raw paid");
    }

    function testFinalizeIdempotentForAlreadySettledSyncChild() public {
        _supply(alice, ETH_IN, WSTETH_MINT);
        uint256 total = composite.wstethOf(alice);

        vm.prank(alice);
        bytes32 reqId = composite.requestExitByWsteth(total, "");

        // First finalize settles the sync child only.
        vm.prank(alice);
        composite.finalizeRequestExit(reqId);

        // A second finalize while the epoch child is still not ready must revert NoChildReady (nothing
        // new can settle), without disturbing the already-settled sync child.
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(CompositeStrategy.NoChildReady.selector));
        composite.finalizeRequestExit(reqId);

        (uint256 settled,) = composite.settlementStatusOf(reqId);
        assertEq(settled, 1, "sync child stays settled");
    }

    function testFinalizeRevertsWhenOnlyEpochChildAndNotReady() public {
        // Route everything to the epoch child, then exit before its epoch elapses.
        uint16[] memory w = new uint16[](2);
        w[0] = 0;
        w[1] = 10_000;
        vm.startPrank(owner);
        composite.setWeights(w);
        composite.setChildEnabled(0, false);
        vm.stopPrank();

        bytes[] memory perChild = new bytes[](1); // one enabled child
        vm.prank(alice);
        composite.supply{value: ETH_IN}(address(0), WSTETH_MINT, abi.encode(perChild));

        uint256 total = composite.wstethOf(alice);
        vm.prank(alice);
        bytes32 reqId = composite.requestExitByWsteth(total, "");

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(CompositeStrategy.NoChildReady.selector));
        composite.finalizeRequestExit(reqId);

        // Once the epoch elapses it settles.
        _advanceEpochs(2);
        vm.prank(alice);
        composite.finalizeRequestExit(reqId);
        (uint256 settled, uint256 subTotal) = composite.settlementStatusOf(reqId);
        assertEq(settled, subTotal, "settles after epoch");
    }

    // ================================================================================
    // A PAUSED EPOCH CHILD MUST NOT BLOCK THE SYNC CHILD'S EXIT (constraint 4)
    // ================================================================================

    function testPausedEpochChildDoesNotBlockSyncExit() public {
        _supply(alice, ETH_IN, WSTETH_MINT);

        // Pause the Symbiotic child's exit feature so its requestExit reverts.
        SymbioticStrategy symbiotic = SymbioticStrategy(payable(_child1()));
        vm.startPrank(owner);
        symbiotic.grantRole(symbiotic.WITHDRAW_PAUSE_ROLE(), owner);
        symbiotic.pauseExit();
        vm.stopPrank();

        uint256 total = composite.wstethOf(alice);
        vm.prank(alice);
        bytes32 reqId = composite.requestExitByWsteth(total, "");

        // Only the sync child recorded a sub-request; the paused epoch child was skipped.
        (, uint256 subTotal) = composite.settlementStatusOf(reqId);
        assertEq(subTotal, 1, "only sync child exited");

        address aaveFwd = composite.childForwarderOf(0, alice);
        assertGt(IERC20(address(wsteth)).balanceOf(aaveFwd), 0, "sync child exited despite paused epoch child");
    }

    // ================================================================================
    // EPOCH CHILD SLASHING: wstethOf decreases, no revert (constraint 5)
    // ================================================================================

    function testEpochChildSlashingLowersWstethOf() public {
        _supply(alice, ETH_IN, WSTETH_MINT);
        uint256 before = composite.wstethOf(alice);

        // Slash half of the Symbiotic child's active balance.
        address symbioticFwd = composite.childForwarderOf(1, alice);
        symbioticVault.slash(symbioticFwd, 1 ether);

        uint256 afterVal = composite.wstethOf(alice);
        assertLt(afterVal, before, "wstethOf decreased after slash");
        assertApproxEqAbs(before - afterVal, 1 ether, 2, "decrease ~= slash");
    }
}
