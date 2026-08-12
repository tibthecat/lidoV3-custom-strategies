// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IStrategy} from "src/interfaces/IStrategy.sol";
import {SymbioticStrategy} from "src/strategy/SymbioticStrategy.sol";

import {SetupSymbioticStrategy} from "./SetupSymbioticStrategy.sol";

/// @dev Symbiotic exits are asynchronous and epoch-bounded: `requestExitByWsteth` queues a withdrawal
/// into the next epoch's bucket, and `finalizeRequestExit` can only claim it once the vault's clock has
/// moved strictly past that epoch. A request made in epoch E buckets into E+1 and matures at E+2.
contract SymbioticStrategyExitTest is SetupSymbioticStrategy {
    uint256 public aliceWsteth;

    function setUp() public override {
        super.setUp();

        aliceWsteth = _mintableFor(alice, 1 ether);
        vm.prank(alice);
        strategy.supply{value: 1 ether}(address(0), aliceWsteth, "");
    }

    // =================================================================================
    // requestExitByWsteth
    // =================================================================================

    /// @dev The withdrawal leaves the active balance immediately, but the wstETH is not yet at the
    /// forwarder — it is queued in the vault until the epoch elapses.
    function test_RequestExit_LeavesActiveBalanceButNotClaimableYet() public {
        vm.prank(alice);
        bytes32 requestId = strategy.requestExitByWsteth(aliceWsteth, "");

        assertTrue(requestId != bytes32(0));
        assertEq(strategy.wstethOf(alice), 0, "active balance should be gone");
        assertEq(wsteth.balanceOf(_forwarderOf(alice)), 0, "wstETH is still queued in the vault, not at the forwarder");
        assertFalse(strategy.isClaimable(requestId), "not claimable in the same epoch it was requested");
    }

    function test_RequestExit_Partial() public {
        uint256 half = aliceWsteth / 2;

        vm.prank(alice);
        strategy.requestExitByWsteth(half, "");

        assertEq(strategy.wstethOf(alice), aliceWsteth - half, "remaining stays active");
    }

    function test_RequestExit_EmitsStrategyExitRequestedWithEpochKeyedId() public {
        bytes memory params = hex"beef";
        uint256 epoch = symbioticVault.currentEpoch() + 1;
        bytes32 expectedId = keccak256(abi.encode(alice, epoch));

        vm.expectEmit(true, true, true, true);
        emit IStrategy.StrategyExitRequested(alice, expectedId, aliceWsteth, params);

        vm.prank(alice);
        bytes32 requestId = strategy.requestExitByWsteth(aliceWsteth, params);

        assertEq(requestId, expectedId);
    }

    function test_RequestExit_RevertWhenZero() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(SymbioticStrategy.ZeroArgument.selector, "_wsteth"));
        strategy.requestExitByWsteth(0, "");
    }

    function test_RequestExit_RevertWhenExceedingPosition() public {
        vm.prank(alice);
        vm.expectRevert();
        strategy.requestExitByWsteth(aliceWsteth + 1, "");
    }

    function test_RequestExit_IdsAreUniqueAcrossUsers() public {
        uint256 bobWsteth = _mintableFor(bob, 1 ether);
        vm.prank(bob);
        strategy.supply{value: 1 ether}(address(0), bobWsteth, "");

        vm.prank(alice);
        bytes32 aliceId = strategy.requestExitByWsteth(1, "");
        vm.prank(bob);
        bytes32 bobId = strategy.requestExitByWsteth(1, "");

        assertTrue(aliceId != bobId);
    }

    /// @dev The vault merges every same-epoch withdrawal from one forwarder into a single bucket, so
    /// the strategy keys the requestId by (user, epoch): two same-epoch exits share the id and their
    /// amounts accumulate onto one request that settles with a single finalize.
    function test_RequestExit_SameEpochRequestsMergeIntoOneId() public {
        vm.startPrank(alice);
        bytes32 first = strategy.requestExitByWsteth(aliceWsteth / 2, "");
        bytes32 second = strategy.requestExitByWsteth(aliceWsteth / 2, "");
        vm.stopPrank();

        assertEq(first, second, "same-epoch requests must share one id");

        SymbioticStrategy.ExitRequest memory request = strategy.getExitRequest(first);
        assertEq(request.wsteth, aliceWsteth, "amounts accumulate onto the merged request");

        _advanceEpochs(2);
        uint256 balBefore = wsteth.balanceOf(_forwarderOf(alice));
        vm.prank(alice);
        strategy.finalizeRequestExit(first);
        assertEq(wsteth.balanceOf(_forwarderOf(alice)) - balBefore, aliceWsteth, "single finalize drains the bucket");
    }

    // =================================================================================
    // finalizeRequestExit
    // =================================================================================

    function test_FinalizeExit_RevertWhenNotYetClaimable() public {
        vm.prank(alice);
        bytes32 requestId = strategy.requestExitByWsteth(aliceWsteth, "");

        // Same epoch as the request: bucket has not matured.
        vm.prank(alice);
        vm.expectRevert(SymbioticStrategy.NotYetClaimable.selector);
        strategy.finalizeRequestExit(requestId);

        // One epoch later the bucket exists but still has not elapsed (matures at E+2).
        _advanceEpochs(1);
        vm.prank(alice);
        vm.expectRevert(SymbioticStrategy.NotYetClaimable.selector);
        strategy.finalizeRequestExit(requestId);
    }

    function test_FinalizeExit_ClaimsToForwarderAfterEpochElapses() public {
        vm.prank(alice);
        bytes32 requestId = strategy.requestExitByWsteth(aliceWsteth, "");

        _advanceEpochs(2);
        assertTrue(strategy.isClaimable(requestId), "claimable once the epoch has elapsed");

        vm.expectEmit(true, true, true, true);
        emit IStrategy.StrategyExitFinalized(alice, requestId, aliceWsteth);

        vm.prank(alice);
        strategy.finalizeRequestExit(requestId);

        assertEq(wsteth.balanceOf(_forwarderOf(alice)), aliceWsteth, "wstETH claimed to the forwarder");
        assertFalse(strategy.isClaimable(requestId), "no longer claimable once finalized");
    }

    function test_FinalizeExit_RevertWhenReplayed() public {
        vm.prank(alice);
        bytes32 requestId = strategy.requestExitByWsteth(aliceWsteth, "");
        _advanceEpochs(2);

        vm.startPrank(alice);
        strategy.finalizeRequestExit(requestId);

        vm.expectRevert(SymbioticStrategy.ExitAlreadyFinalized.selector);
        strategy.finalizeRequestExit(requestId);
        vm.stopPrank();
    }

    function test_FinalizeExit_RevertWhenUnknownRequest() public {
        vm.prank(alice);
        vm.expectRevert(SymbioticStrategy.ExitRequestNotFound.selector);
        strategy.finalizeRequestExit(keccak256("nope"));
    }

    function test_FinalizeExit_RevertWhenNotRequestOwner() public {
        vm.prank(alice);
        bytes32 requestId = strategy.requestExitByWsteth(aliceWsteth, "");
        _advanceEpochs(2);

        vm.prank(bob);
        vm.expectRevert(SymbioticStrategy.NotRequestOwner.selector);
        strategy.finalizeRequestExit(requestId);
    }

    // =================================================================================
    // CONCURRENT REQUESTS SPANNING EPOCHS
    // =================================================================================

    /// @dev Requests made in different epochs bucket into different epochs and mature independently:
    /// the earlier one becomes claimable first while the later one still reverts.
    function test_ConcurrentRequests_AcrossEpochsMatureIndependently() public {
        uint256 half = aliceWsteth / 2;

        vm.prank(alice);
        bytes32 firstId = strategy.requestExitByWsteth(half, ""); // buckets into epoch 1

        _advanceEpochs(1); // now in epoch 1

        vm.prank(alice);
        bytes32 secondId = strategy.requestExitByWsteth(half, ""); // buckets into epoch 2

        assertTrue(firstId != secondId, "different epochs -> different ids");

        _advanceEpochs(1); // now in epoch 2: first (bucket 1) matured, second (bucket 2) not

        assertTrue(strategy.isClaimable(firstId), "first request matured");
        assertFalse(strategy.isClaimable(secondId), "second request not yet matured");

        vm.prank(alice);
        strategy.finalizeRequestExit(firstId);

        vm.prank(alice);
        vm.expectRevert(SymbioticStrategy.NotYetClaimable.selector);
        strategy.finalizeRequestExit(secondId);

        _advanceEpochs(1); // now in epoch 3: second matured
        vm.prank(alice);
        strategy.finalizeRequestExit(secondId);

        assertEq(wsteth.balanceOf(_forwarderOf(alice)), aliceWsteth, "both halves eventually claimed");
    }

    // =================================================================================
    // claimableAt
    // =================================================================================

    function test_ClaimableAt_ReturnsEpochBoundaryTimestamp() public {
        vm.prank(alice);
        bytes32 requestId = strategy.requestExitByWsteth(aliceWsteth, "");

        // Bucketed into epoch 1, matures when the vault reaches epoch 2.
        uint256 expected = symbioticVault.GENESIS() + 2 * EPOCH_DURATION;
        assertEq(strategy.claimableAt(requestId), expected);

        // At exactly that timestamp the request is claimable.
        vm.warp(expected);
        assertTrue(strategy.isClaimable(requestId));
    }

    function test_ClaimableAt_ZeroForUnknownOrFinalized() public {
        assertEq(strategy.claimableAt(keccak256("nope")), 0, "unknown request");

        vm.prank(alice);
        bytes32 requestId = strategy.requestExitByWsteth(aliceWsteth, "");
        _advanceEpochs(2);
        vm.prank(alice);
        strategy.finalizeRequestExit(requestId);

        assertEq(strategy.claimableAt(requestId), 0, "finalized request");
    }

    // =================================================================================
    // burnWsteth
    // =================================================================================

    function test_BurnWsteth_ReducesMintedDebt() public {
        vm.prank(alice);
        bytes32 requestId = strategy.requestExitByWsteth(aliceWsteth, "");
        _advanceEpochs(2);
        vm.prank(alice);
        strategy.finalizeRequestExit(requestId);

        uint256 mintedBefore = strategy.mintedStethSharesOf(alice);
        assertGt(mintedBefore, 0);

        vm.prank(alice);
        strategy.burnWsteth(aliceWsteth);

        assertLt(strategy.mintedStethSharesOf(alice), mintedBefore, "burn should reduce pool debt");
        assertEq(wsteth.balanceOf(_forwarderOf(alice)), 0, "burned wstETH should leave the forwarder");
    }

    function test_BurnWsteth_RevertWhenZero() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(SymbioticStrategy.ZeroArgument.selector, "_wstethToBurn"));
        strategy.burnWsteth(0);
    }

    /// @dev The position is locked in the vault as active balance; until a withdraw/claim round trip
    /// completes, the forwarder holds no raw wstETH to burn.
    function test_BurnWsteth_RevertWhileStillInVault() public {
        vm.prank(alice);
        vm.expectRevert();
        strategy.burnWsteth(aliceWsteth);
    }

    // =================================================================================
    // FULL ROUND TRIP
    // =================================================================================

    function test_RoundTrip_SupplyExitBurnWithdraw() public {
        vm.prank(alice);
        bytes32 requestId = strategy.requestExitByWsteth(aliceWsteth, "");
        _advanceEpochs(2);

        vm.startPrank(alice);
        strategy.finalizeRequestExit(requestId);

        uint256 mintedStethShares = strategy.mintedStethSharesOf(alice);
        uint256 stvBalance = strategy.stvOf(alice);

        // wstETH -> stETH -> shares round-tripping leaves a dust residual, which must be passed as the
        // rebalance amount or the pool's collateralization invariant blocks the withdrawal.
        uint256 wstethToBurn = Math.min(mintedStethShares, aliceWsteth);
        uint256 sharesAfterUnwrapping = steth.getSharesByPooledEth(steth.getPooledEthByShares(wstethToBurn));
        uint256 stethSharesToRebalance =
            mintedStethShares > sharesAfterUnwrapping ? mintedStethShares - sharesAfterUnwrapping : 0;

        strategy.burnWsteth(wstethToBurn);
        strategy.requestWithdrawalFromPool(alice, stvBalance, stethSharesToRebalance);
        vm.stopPrank();

        assertLt(strategy.mintedStethSharesOf(alice), mintedStethShares);
        assertEq(strategy.stvOf(alice), 0, "all stv should have left the forwarder");
    }
}
