// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IStrategy} from "src/interfaces/IStrategy.sol";
import {AaveStrategy} from "src/strategy/AaveStrategy.sol";

import {SetupAaveStrategy} from "./SetupAaveStrategy.sol";

contract AaveStrategyExitTest is SetupAaveStrategy {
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

    /// @dev Aave's withdraw() is synchronous, so the position is already settled by the time
    /// requestExitByWsteth returns — finalizeRequestExit is pure bookkeeping.
    function test_RequestExit_WithdrawsFromAaveImmediately() public {
        vm.prank(alice);
        bytes32 requestId = strategy.requestExitByWsteth(aliceWsteth, "");

        assertTrue(requestId != bytes32(0));
        assertEq(strategy.wstethOf(alice), 0, "aWSTETH position should be gone");
        assertEq(wsteth.balanceOf(_forwarderOf(alice)), aliceWsteth, "raw wstETH should sit at the forwarder");
    }

    function test_RequestExit_Partial() public {
        uint256 half = aliceWsteth / 2;

        vm.prank(alice);
        strategy.requestExitByWsteth(half, "");

        assertEq(strategy.wstethOf(alice), aliceWsteth - half);
        assertEq(wsteth.balanceOf(_forwarderOf(alice)), half);
    }

    /// @dev requestId is locally derived (Aave has no withdrawal ticket of its own) as
    /// keccak256(user, withdrawnAmount, nonce, timestamp), with the nonce starting at 0.
    function test_RequestExit_EmitsStrategyExitRequestedWithDerivedId() public {
        bytes memory params = hex"beef";
        bytes32 expectedId = keccak256(abi.encode(alice, aliceWsteth, uint256(0), block.timestamp));

        vm.expectEmit(true, true, true, true);
        emit IStrategy.StrategyExitRequested(alice, expectedId, aliceWsteth, params);

        vm.prank(alice);
        bytes32 requestId = strategy.requestExitByWsteth(aliceWsteth, params);

        assertEq(requestId, expectedId);
    }

    function test_RequestExit_RevertWhenZero() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(AaveStrategy.ZeroArgument.selector, "_wsteth"));
        strategy.requestExitByWsteth(0, "");
    }

    function test_RequestExit_RevertWhenExceedingPosition() public {
        vm.prank(alice);
        vm.expectRevert();
        strategy.requestExitByWsteth(aliceWsteth + 1, "");
    }

    /// @dev requestId mixes in a per-strategy nonce, so two identical requests in the same block
    /// still produce distinct ids rather than clobbering each other's bookkeeping.
    function test_RequestExit_IdsAreUniqueWithinABlock() public {
        vm.startPrank(alice);
        bytes32 first = strategy.requestExitByWsteth(aliceWsteth / 2, "");
        bytes32 second = strategy.requestExitByWsteth(aliceWsteth / 2, "");
        vm.stopPrank();

        assertTrue(first != second, "nonce must disambiguate same-amount, same-block requests");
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

    // =================================================================================
    // finalizeRequestExit
    // =================================================================================

    function test_FinalizeExit_EmitsAndClosesRequest() public {
        vm.prank(alice);
        bytes32 requestId = strategy.requestExitByWsteth(aliceWsteth, "");

        vm.expectEmit(true, true, true, true);
        emit IStrategy.StrategyExitFinalized(alice, requestId, aliceWsteth);

        vm.prank(alice);
        strategy.finalizeRequestExit(requestId);
    }

    function test_FinalizeExit_RevertWhenReplayed() public {
        vm.prank(alice);
        bytes32 requestId = strategy.requestExitByWsteth(aliceWsteth, "");

        vm.startPrank(alice);
        strategy.finalizeRequestExit(requestId);

        vm.expectRevert(AaveStrategy.ExitAlreadyFinalized.selector);
        strategy.finalizeRequestExit(requestId);
        vm.stopPrank();
    }

    function test_FinalizeExit_RevertWhenUnknownRequest() public {
        vm.prank(alice);
        vm.expectRevert(AaveStrategy.ExitRequestNotFound.selector);
        strategy.finalizeRequestExit(keccak256("nope"));
    }

    function test_FinalizeExit_RevertWhenNotRequestOwner() public {
        vm.prank(alice);
        bytes32 requestId = strategy.requestExitByWsteth(aliceWsteth, "");

        vm.prank(bob);
        vm.expectRevert(AaveStrategy.NotRequestOwner.selector);
        strategy.finalizeRequestExit(requestId);
    }

    // =================================================================================
    // burnWsteth
    // =================================================================================

    function test_BurnWsteth_ReducesMintedDebt() public {
        vm.prank(alice);
        strategy.requestExitByWsteth(aliceWsteth, "");

        uint256 mintedBefore = strategy.mintedStethSharesOf(alice);
        assertGt(mintedBefore, 0);

        vm.prank(alice);
        strategy.burnWsteth(aliceWsteth);

        assertLt(strategy.mintedStethSharesOf(alice), mintedBefore, "burn should reduce pool debt");
        assertEq(wsteth.balanceOf(_forwarderOf(alice)), 0, "burned wstETH should leave the forwarder");
    }

    function test_BurnWsteth_RevertWhenZero() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(AaveStrategy.ZeroArgument.selector, "_wstethToBurn"));
        strategy.burnWsteth(0);
    }

    function test_BurnWsteth_RevertWithoutWsteth() public {
        // Position is still in Aave as aWSTETH, so the forwarder holds no raw wstETH to burn.
        vm.prank(alice);
        vm.expectRevert();
        strategy.burnWsteth(aliceWsteth);
    }

    // =================================================================================
    // FULL ROUND TRIP
    // =================================================================================

    function test_RoundTrip_SupplyExitBurnWithdraw() public {
        vm.startPrank(alice);
        bytes32 requestId = strategy.requestExitByWsteth(aliceWsteth, "");
        strategy.finalizeRequestExit(requestId);

        uint256 mintedStethShares = strategy.mintedStethSharesOf(alice);
        uint256 stvBalance = strategy.stvOf(alice);

        // wstETH -> stETH -> shares round-tripping leaves a dust residual, which must be passed as
        // the rebalance amount or the pool's collateralization invariant blocks the withdrawal.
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

    function test_RequestWithdrawalFromPool_ForwardsToWithdrawalQueue() public {
        vm.prank(alice);
        strategy.requestExitByWsteth(aliceWsteth, "");

        vm.startPrank(alice);
        strategy.burnWsteth(Math.min(strategy.mintedStethSharesOf(alice), aliceWsteth));
        vm.stopPrank();

        uint256 stvBefore = strategy.stvOf(alice);
        assertGt(stvBefore, 0);

        vm.prank(alice);
        strategy.requestWithdrawalFromPool(alice, stvBefore / 2, 0);

        assertEq(strategy.stvOf(alice), stvBefore - stvBefore / 2);
    }
}
