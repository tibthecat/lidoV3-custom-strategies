// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {StvStETHPool} from "src/StvStETHPool.sol";
import {WithdrawalQueue} from "src/WithdrawalQueue.sol";
import {IWstETH} from "src/interfaces/core/IWstETH.sol";
import {IStETH} from "src/interfaces/core/IStETH.sol";
import {StvStETHPoolHarness} from "test/utils/StvStETHPoolHarness.sol";

/**
 * @title VaultLifecycleWstETHTest
 * @notice Integration tests for deposit → mint wstETH → redeem lifecycle
 * @dev Focuses on vault lifecycle, reserve ratio impact, accounting, and withdrawal edge cases
 */
contract VaultLifecycleWstETHTest is StvStETHPoolHarness {
    function setUp() public {
        _initializeCore();
    }

    uint256 public constant DEFAULT_WRAPPER_RR_GAP = 1000; // 10%

    /**
     * @dev Test the complete lifecycle: deposit ETH → mint wstETH → redeem ETH
     * @dev Covers reserve ratio impact, accounting, and withdrawal edge cases
     */
    function test_deposit_mint_wsteth_redeem_lifecycle() public {
        // Deploy a StvStETHPool with minting enabled and reserve ratio gap
        WrapperContext memory ctx = _deployStvStETHPool(true, 0, DEFAULT_WRAPPER_RR_GAP);
        StvStETHPool pool = stvStETHPool(ctx);
        IWstETH wsteth = core.wsteth(); // Fixed: access core directly from harness
        IStETH steth = core.steth();    // Fixed: access core directly from harness
        WithdrawalQueue withdrawalQueue = ctx.withdrawalQueue;

        // Initial state checks
        _assertUniversalInvariants("Initial", ctx);
        assertEq(steth.totalSupply(), 0, "Initial stETH supply should be 0");
        assertEq(wsteth.totalSupply(), 0, "Initial wstETH supply should be 0");
        assertEq(pool.balanceOf(address(this)), 0, "Initial stv balance should be 0");
        assertEq(pool.mintedStethSharesOf(address(this)), 0, "Initial minted stETH shares should be 0");
        assertEq(wsteth.balanceOf(address(this)), 0, "Initial wstETH balance should be 0");

        // ========== STEP 1: Deposit ETH ==========
        uint256 depositAmount = 10 ether;
        uint256 expectedStvFromDeposit = pool.previewDeposit(depositAmount);

        vm.prank(USER1);
        pool.depositETH{value: depositAmount}(USER1, address(0));

        _assertUniversalInvariants("After Deposit", ctx);
        
        // Verify deposit accounting
        assertEq(pool.balanceOf(USER1), expectedStvFromDeposit, "USER1 stv balance should match preview");
        assertEq(pool.mintedStethSharesOf(USER1), 0, "USER1 should have 0 minted stETH shares after deposit only");
        assertEq(steth.balanceOf(USER1), 0, "USER1 should have 0 stETH balance");
        assertEq(wsteth.balanceOf(USER1), 0, "USER1 should have 0 wstETH balance");
        assertEq(ctx.dashboard.liabilityShares(), 0, "Vault liability shares should be 0 after deposit only");

        // ========== STEP 2: Mint wstETH ==========
        // Calculate how much wstETH we can mint based on reserve ratio
        uint256 maxMintableWsteth = pool.remainingMintingCapacitySharesOf(USER1, 0);
        assertGt(maxMintableWsteth, 0, "Should have minting capacity after deposit");
        
        // Mint half of the available capacity
        uint256 wstethToMint = maxMintableWsteth / 2;
        uint256 expectedStethShares = wstethToMint; // 1:1 ratio for accounting
        
        // Approve and mint wstETH
        vm.prank(USER1);
        wsteth.approve(address(pool), wstethToMint);
        
        vm.prank(USER1);
        pool.mintWsteth(wstethToMint);

        _assertUniversalInvariants("After Minting", ctx);
        
        // Verify minting accounting
        assertEq(pool.balanceOf(USER1), expectedStvFromDeposit, "stv balance should remain same after minting");
        assertEq(pool.mintedStethSharesOf(USER1), expectedStethShares, "USER1 should have minted stETH shares");
        assertEq(steth.balanceOf(USER1), 0, "USER1 should still have 0 stETH balance (wstETH is wrapped)");
        assertEq(wsteth.balanceOf(USER1), wstethToMint, "USER1 should have wstETH balance");
        assertEq(ctx.dashboard.liabilityShares(), expectedStethShares, "Vault liability shares should match minted shares");
        
        // Verify reserve ratio impact
        uint256 requiredStvForShares = pool.calcStvToLockForStethShares(pool.mintedStethSharesOf(USER1));
        assertGe(pool.balanceOf(USER1), requiredStvForShares, "USER1 should maintain reserve ratio");
        
        // Remaining minting capacity should be reduced
        uint256 remainingCapacity = pool.remainingMintingCapacitySharesOf(USER1, 0);
        assertLt(remainingCapacity, maxMintableWsteth, "Remaining capacity should decrease after minting");
        assertEq(remainingCapacity, maxMintableWsteth - wstethToMint, "Remaining capacity should be exactly what's left");

        // ========== STEP 3: Test withdrawal edge cases ==========
        
        // Edge case 1: Try to withdraw more than allowed by reserve ratio (should fail)
        uint256 excessiveWithdrawal = pool.balanceOf(USER1) + 1;
        vm.prank(USER1);
        vm.expectRevert(StvStETHPool.InsufficientReservedBalance.selector);
        withdrawalQueue.requestWithdrawal(USER1, excessiveWithdrawal, 0);
        
        // Edge case 2: Try to withdraw without burning wstETH when liability exists (should fail)
        uint256 withdrawableStv = pool.unlockedStvOf(USER1);
        assertLt(withdrawableStv, pool.balanceOf(USER1), "Withdrawable stv should be less than total balance due to liability");
        
        vm.prank(USER1);
        vm.expectRevert(StvStETHPool.InsufficientReservedBalance.selector);
        withdrawalQueue.requestWithdrawal(USER1, withdrawableStv, 0);
        
        // Edge case 3: Withdrawal with insufficient wstETH allowance (should fail)
        uint256 wstethToBurnForWithdrawal = pool.stethSharesToBurnForStvOf(USER1, withdrawableStv);
        vm.prank(USER1);
        vm.expectRevert("ERC20: transfer amount exceeds allowance");
        pool.burnWsteth(wstethToBurnForWithdrawal); // No approval set
        
        // ========== STEP 4: Proper withdrawal with wstETH burning ==========
        
        // Approve and burn wstETH for withdrawal
        vm.prank(USER1);
        wsteth.approve(address(pool), wstethToBurnForWithdrawal);
        
        vm.prank(USER1);
        pool.burnWsteth(wstethToBurnForWithdrawal);
        
        assertEq(wsteth.balanceOf(USER1), wstethToMint - wstethToBurnForWithdrawal, "USER1 wstETH balance should decrease by burned amount");
        assertEq(pool.mintedStethSharesOf(USER1), 0, "USER1 should have 0 minted stETH shares after burning");
        
        // Now request withdrawal should succeed
        vm.prank(USER1);
        uint256 requestId = withdrawalQueue.requestWithdrawal(USER1, withdrawableStv, 0);
        
        // Process withdrawal through timelock
        vm.warp(block.timestamp + withdrawalQueue.MIN_WITHDRAWAL_DELAY_TIME_IN_SECONDS() + 1);
        vm.prank(NODE_OPERATOR);
        withdrawalQueue.finalize(1, address(0));
        
        // Claim withdrawal
        uint256 userEthBalanceBefore = USER1.balance;
        vm.prank(USER1);
        withdrawalQueue.claimWithdrawal(USER1, requestId);
        uint256 userEthBalanceAfter = USER1.balance;
        
        // Verify withdrawal accounting
        assertGt(userEthBalanceAfter, userEthBalanceBefore, "USER1 ETH balance should increase");
        assertEq(pool.balanceOf(USER1), 0, "USER1 stv balance should be 0 after full withdrawal");
        assertEq(wsteth.balanceOf(USER1), 0, "USER1 wstETH balance should be 0 after withdrawal");
        assertEq(ctx.dashboard.liabilityShares(), 0, "Vault liability shares should be 0 after full withdrawal");
        
        // ========== STEP 5: Test reserve ratio dynamics with vault value changes ==========
        
        // Deposit again to test reserve ratio dynamics
        vm.prank(USER1);
        pool.depositETH{value: depositAmount}(USER1, address(0));
        
        // Mint maximum wstETH
        uint256 maxMintableAfterDeposit = pool.remainingMintingCapacitySharesOf(USER1, 0);
        vm.prank(USER1);
        wsteth.approve(address(pool), maxMintableAfterDeposit);
        vm.prank(USER1);
        pool.mintWsteth(maxMintableAfterDeposit);
        
        // Simulate vault underperformance (should reduce minting capacity)
        vm.warp(block.timestamp + 1 days);
        reportVaultValueChangeNoFees(ctx, 90_00); // -10% vault performance
        
        // After underperformance, remaining minting capacity should be affected
        uint256 capacityAfterUnderperformance = pool.remainingMintingCapacitySharesOf(USER1, 0);
        assertLt(capacityAfterUnderperformance, maxMintableAfterDeposit, "Capacity should decrease after vault underperformance");
        
        // Simulate vault overperformance (should increase minting capacity)
        vm.warp(block.timestamp + 1 days);
        reportVaultValueChangeNoFees(ctx, 120_00); // +20% vault performance (net +10% from original)
        
        uint256 capacityAfterOverperformance = pool.remainingMintingCapacitySharesOf(USER1, 0);
        assertGt(capacityAfterOverperformance, capacityAfterUnderperformance, "Capacity should increase after vault overperformance");
        
        // Final withdrawal test
        vm.prank(USER1);
        wsteth.approve(address(pool), pool.mintedStethSharesOf(USER1));
        vm.prank(USER1);
        pool.burnWsteth(pool.mintedStethSharesOf(USER1));
        
        vm.prank(USER1);
        uint256 finalRequestId = withdrawalQueue.requestWithdrawal(USER1, pool.balanceOf(USER1), 0);
        
        vm.warp(block.timestamp + withdrawalQueue.MIN_WITHDRAWAL_DELAY_TIME_IN_SECONDS() + 1);
        vm.prank(NODE_OPERATOR);
        withdrawalQueue.finalize(1, address(0));
        
        vm.prank(USER1);
        withdrawalQueue.claimWithdrawal(USER1, finalRequestId);
        
        // Final state should be clean
        assertEq(pool.balanceOf(USER1), 0, "Final stv balance should be 0");
        assertEq(pool.mintedStethSharesOf(USER1), 0, "Final minted stETH shares should be 0");
        assertEq(wsteth.balanceOf(USER1), 0, "Final wstETH balance should be 0");
        assertEq(ctx.dashboard.liabilityShares(), 0, "Final vault liability shares should be 0");
    }
}