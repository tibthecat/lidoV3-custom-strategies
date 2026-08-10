// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IStrategy} from "src/interfaces/IStrategy.sol";
import {AaveLeverageStrategy} from "src/strategy/AaveLeverageStrategy.sol";

import {SetupAaveLeverageStrategy} from "./SetupAaveLeverageStrategy.sol";

contract AaveLeverageStrategyExitTest is SetupAaveLeverageStrategy {
    uint256 public baseWsteth;

    function setUp() public override {
        super.setUp();
        baseWsteth = _openBasePosition(alice, 4 ether);
    }

    /// @dev Opens leverage on top of alice's base position and returns the resulting debt.
    function _buildLeverage(uint256 flashBorrowWeth) internal returns (uint256 debt) {
        bytes memory params = abi.encode(flashBorrowWeth, _mintableFor(alice, flashBorrowWeth));
        vm.prank(alice);
        strategy.supply(address(0), 0, params);
        debt = strategy.debtWethOf(alice);
    }

    // =================================================================================
    // PLAIN EXIT (no debt / empty params)
    // =================================================================================

    function test_RequestExit_PlainWithdrawWhenParamsEmpty() public {
        vm.prank(alice);
        bytes32 requestId = strategy.requestExitByWsteth(baseWsteth, "");

        assertTrue(requestId != bytes32(0));
        assertEq(strategy.wstethOf(alice), 0, "collateral fully withdrawn");
        assertEq(wsteth.balanceOf(_forwarderOf(alice)), baseWsteth, "raw wstETH lands at the forwarder");
    }

    function test_RequestExit_PartialPlainWithdraw() public {
        uint256 half = baseWsteth / 2;

        vm.prank(alice);
        strategy.requestExitByWsteth(half, "");

        assertEq(strategy.wstethOf(alice), baseWsteth - half);
        assertEq(wsteth.balanceOf(_forwarderOf(alice)), half);
    }

    function test_RequestExit_RevertWhenZero() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(AaveLeverageStrategy.ZeroArgument.selector, "_wsteth"));
        strategy.requestExitByWsteth(0, "");
    }

    /// @dev requestId derivation uses a *per-user* nonce here (unlike AaveStrategy's global one),
    /// so two same-block requests from one user must still differ.
    function test_RequestExit_IdsAreUniqueWithinABlock() public {
        vm.startPrank(alice);
        bytes32 first = strategy.requestExitByWsteth(baseWsteth / 4, "");
        bytes32 second = strategy.requestExitByWsteth(baseWsteth / 4, "");
        vm.stopPrank();

        assertTrue(first != second);
    }

    function test_RequestExit_EmitsWithDerivedId() public {
        bytes32 expectedId = keccak256(abi.encode(alice, baseWsteth, uint256(0), block.timestamp));

        vm.expectEmit(true, true, true, true);
        emit IStrategy.StrategyExitRequested(alice, expectedId, baseWsteth, "");

        vm.prank(alice);
        assertEq(strategy.requestExitByWsteth(baseWsteth, ""), expectedId);
    }

    // =================================================================================
    // LEVERAGED UNWIND
    // =================================================================================

    /// @dev The unwind leg flash-borrows WETH, repays debt with it, withdraws collateral, and
    /// swaps part of that collateral back to WETH to close the flash loan — a market swap is
    /// unavoidable here because Lido's real unstaking is asynchronous.
    function test_RequestExit_UnwindRepaysDebtAndReturnsRemainder() public {
        uint256 debt = _buildLeverage(1 ether);
        assertGt(debt, 0);

        uint256 collateral = strategy.wstethOf(alice);
        uint256 repayWeth = debt / 2;

        // Swap enough collateral to cover the flash loan plus its 0.05% premium and the adapter's
        // 0.10% fee, with headroom.
        uint256 wstethToSwap = ((repayWeth * 1e27) / WSTETH_PRICE_IN_WETH_RAY) * 102 / 100;
        uint256 toWithdraw = wstethToSwap * 2;
        assertLt(toWithdraw, collateral);

        address fwd = _forwarderOf(alice);
        bytes memory params = abi.encode(repayWeth, wstethToSwap, uint256(0));

        vm.prank(alice);
        strategy.requestExitByWsteth(toWithdraw, params);

        assertLt(strategy.debtWethOf(alice), debt, "debt should be reduced by the repayment");
        assertEq(strategy.wstethOf(alice), collateral - toWithdraw, "collateral reduced by the withdrawal");
        assertGt(wsteth.balanceOf(fwd), 0, "unswapped collateral remainder returns to the forwarder");
        assertEq(wsteth.balanceOf(address(strategy)), 0, "strategy must not retain wstETH");
    }

    /// @dev previewUnwind sizes the swap against worst-case slippage, so on the mock's benign
    /// execution it over-recovers WETH. That surplus must not strand in the strategy — it is swept
    /// to the forwarder alongside the unswapped wstETH remainder.
    function test_RequestExit_UnwindSweepsOverRecoveredWethToForwarder() public {
        uint256 debt = _buildLeverage(1 ether);
        address fwd = _forwarderOf(alice);
        uint256 collateral = strategy.wstethOf(alice);

        uint256 priceWad = WSTETH_PRICE_IN_WETH_RAY / 1e9; // ray -> wad
        (uint256 swap, uint256 minOut) = strategy.previewUnwind(debt, priceWad, 200);
        bytes memory params = abi.encode(debt, swap, minOut);

        assertEq(weth.balanceOf(fwd), 0, "forwarder holds no WETH before the unwind");

        vm.prank(alice);
        strategy.requestExitByWsteth(collateral, params);

        assertEq(weth.balanceOf(address(strategy)), 0, "strategy must not retain WETH");
        assertGt(weth.balanceOf(fwd), 0, "over-recovered WETH is swept to the forwarder");
    }

    function test_RequestExit_UnwindEmitsLeverageUnwound() public {
        uint256 debt = _buildLeverage(1 ether);

        uint256 repayWeth = debt / 2;
        uint256 wstethToSwap = ((repayWeth * 1e27) / WSTETH_PRICE_IN_WETH_RAY) * 102 / 100;
        uint256 toWithdraw = wstethToSwap * 2;
        bytes memory params = abi.encode(repayWeth, wstethToSwap, uint256(0));

        vm.expectEmit(true, true, true, true);
        emit AaveLeverageStrategy.LeverageUnwound(alice, repayWeth, toWithdraw);

        vm.prank(alice);
        strategy.requestExitByWsteth(toWithdraw, params);
    }

    /// @dev Swapping more than the amount being withdrawn would dip into collateral that was never
    /// pulled out of Aave, so it is rejected up front.
    function test_RequestExit_RevertWhenSwapExceedsWithdrawal() public {
        uint256 debt = _buildLeverage(1 ether);

        uint256 toWithdraw = 1 ether;
        uint256 wstethToSwap = toWithdraw + 1;
        bytes memory params = abi.encode(debt / 2, wstethToSwap, uint256(0));

        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(
                AaveLeverageStrategy.CollateralExceedsWithdrawAmount.selector, wstethToSwap, toWithdraw
            )
        );
        strategy.requestExitByWsteth(toWithdraw, params);
    }

    /// @dev The swap adapter's slippage floor is one of only three on-chain safety nets (there is
    /// no price oracle), so an unmeetable minimum must revert the whole unwind.
    function test_RequestExit_RevertWhenSwapSlippageFloorUnmet() public {
        uint256 debt = _buildLeverage(1 ether);

        uint256 repayWeth = debt / 2;
        uint256 wstethToSwap = ((repayWeth * 1e27) / WSTETH_PRICE_IN_WETH_RAY) * 102 / 100;
        uint256 toWithdraw = wstethToSwap * 2;
        uint256 impossibleMinOut = type(uint128).max;
        bytes memory params = abi.encode(repayWeth, wstethToSwap, impossibleMinOut);

        uint256 collateralBefore = strategy.wstethOf(alice);

        vm.prank(alice);
        vm.expectRevert();
        strategy.requestExitByWsteth(toWithdraw, params);

        assertEq(strategy.wstethOf(alice), collateralBefore, "failed unwind must leave the position untouched");
        assertEq(strategy.debtWethOf(alice), debt);
    }

    /// @dev Withdrawing so much collateral that the remaining debt breaches the floor must revert.
    function test_RequestExit_RevertWhenUnwindWouldBreachHealthFactorFloor() public {
        uint256 debt = _buildLeverage(1 ether);

        // Repay almost nothing but withdraw nearly all the collateral.
        uint256 repayWeth = 1;
        uint256 wstethToSwap = 0.01 ether;
        uint256 toWithdraw = strategy.wstethOf(alice) - 0.01 ether;
        bytes memory params = abi.encode(repayWeth, wstethToSwap, uint256(0));

        vm.prank(alice);
        vm.expectRevert();
        strategy.requestExitByWsteth(toWithdraw, params);

        assertEq(strategy.debtWethOf(alice), debt, "reverted unwind must not change debt");
    }

    /// @dev A zero flash-borrow amount falls through to the plain synchronous withdraw path even
    /// when params are supplied.
    function test_RequestExit_ZeroFlashBorrowFallsBackToPlainWithdraw() public {
        _buildLeverage(1 ether);
        uint256 collateral = strategy.wstethOf(alice);

        bytes memory params = abi.encode(uint256(0), uint256(0), uint256(0));

        vm.prank(alice);
        strategy.requestExitByWsteth(1 ether, params);

        assertEq(strategy.wstethOf(alice), collateral - 1 ether);
        assertEq(wsteth.balanceOf(_forwarderOf(alice)), 1 ether);
    }

    // =================================================================================
    // FINALIZE
    // =================================================================================

    function test_FinalizeExit_EmitsAndClosesRequest() public {
        vm.prank(alice);
        bytes32 requestId = strategy.requestExitByWsteth(baseWsteth, "");

        vm.expectEmit(true, true, true, true);
        emit IStrategy.StrategyExitFinalized(alice, requestId, baseWsteth);

        vm.prank(alice);
        strategy.finalizeRequestExit(requestId);
    }

    function test_FinalizeExit_RevertWhenReplayed() public {
        vm.prank(alice);
        bytes32 requestId = strategy.requestExitByWsteth(baseWsteth, "");

        vm.startPrank(alice);
        strategy.finalizeRequestExit(requestId);

        vm.expectRevert(abi.encodeWithSelector(AaveLeverageStrategy.ExitRequestAlreadyFinalized.selector, requestId));
        strategy.finalizeRequestExit(requestId);
        vm.stopPrank();
    }

    function test_FinalizeExit_RevertWhenUnknownRequest() public {
        bytes32 unknown = keccak256("nope");

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(AaveLeverageStrategy.ExitRequestNotFound.selector, unknown));
        strategy.finalizeRequestExit(unknown);
    }

    function test_FinalizeExit_RevertWhenNotRequestOwner() public {
        vm.prank(alice);
        bytes32 requestId = strategy.requestExitByWsteth(baseWsteth, "");

        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(AaveLeverageStrategy.NotExitRequestOwner.selector, requestId, bob));
        strategy.finalizeRequestExit(requestId);
    }

    // =================================================================================
    // burnWsteth / pool withdrawal
    // =================================================================================

    function test_BurnWsteth_ReducesMintedDebt() public {
        vm.prank(alice);
        strategy.requestExitByWsteth(baseWsteth, "");

        uint256 mintedBefore = strategy.mintedStethSharesOf(alice);

        vm.prank(alice);
        strategy.burnWsteth(baseWsteth);

        assertLt(strategy.mintedStethSharesOf(alice), mintedBefore);
    }

    function test_RequestWithdrawalFromPool_MovesStvOutOfForwarder() public {
        vm.prank(alice);
        strategy.requestExitByWsteth(baseWsteth, "");

        uint256 toBurn = Math.min(strategy.mintedStethSharesOf(alice), baseWsteth);
        vm.prank(alice);
        strategy.burnWsteth(toBurn);

        uint256 stvBefore = strategy.stvOf(alice);
        assertGt(stvBefore, 0);

        vm.prank(alice);
        strategy.requestWithdrawalFromPool(alice, stvBefore / 2, 0);

        assertEq(strategy.stvOf(alice), stvBefore - stvBefore / 2);
    }
}
