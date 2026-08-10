// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {AaveLeverageStrategy} from "src/strategy/AaveLeverageStrategy.sol";

import {MockERC20} from "test/mocks/MockERC20.sol";

import {SetupAaveLeverageStrategy} from "./SetupAaveLeverageStrategy.sol";

contract AaveLeverageStrategyViewsTest is SetupAaveLeverageStrategy {
    // =================================================================================
    // EMPTY POSITION
    // =================================================================================

    function test_Views_ReturnZeroBeforeAnyForwarderExists() public view {
        assertEq(_forwarderOf(alice).code.length, 0);

        assertEq(strategy.wstethOf(alice), 0);
        assertEq(strategy.debtWethOf(alice), 0);
        assertEq(strategy.stvOf(alice), 0);
        assertEq(strategy.mintedStethSharesOf(alice), 0);
        assertEq(strategy.healthFactorOf(alice), type(uint256).max, "no debt means no liquidation risk");
    }

    function test_RemainingMintingCapacity_IsForwarderScoped() public view {
        assertEq(
            strategy.remainingMintingCapacitySharesOf(alice, 1 ether),
            pool.remainingMintingCapacitySharesOf(_forwarderOf(alice), 1 ether)
        );
    }

    // =================================================================================
    // POPULATED POSITION
    // =================================================================================

    function test_Views_TrackTheForwarder() public {
        uint256 supplied = _openBasePosition(alice, 4 ether);
        address fwd = _forwarderOf(alice);

        assertEq(strategy.wstethOf(alice), aToken.balanceOf(fwd));
        assertEq(strategy.wstethOf(alice), supplied);
        assertEq(strategy.debtWethOf(alice), debtWeth.balanceOf(fwd));
        assertEq(strategy.stvOf(alice), pool.balanceOf(fwd));
        assertEq(strategy.mintedStethSharesOf(alice), pool.mintedStethSharesOf(fwd));
    }

    /// @dev wstethOf is deliberately *gross* collateral — it does not net out WETH debt. Callers
    /// wanting net exposure must combine it with debtWethOf and a price they trust.
    function test_WstethOf_IsGrossCollateralNotNetOfDebt() public {
        _openBasePosition(alice, 4 ether);
        uint256 collateralBefore = strategy.wstethOf(alice);

        uint256 flash = 1 ether;
        bytes memory params = abi.encode(flash, _mintableFor(alice, flash));
        vm.prank(alice);
        strategy.supply(address(0), 0, params);

        assertGt(strategy.debtWethOf(alice), 0);
        assertGt(strategy.wstethOf(alice), collateralBefore, "collateral grows even though debt was opened");
    }

    function test_HealthFactor_FallsAsLeverageIsAdded() public {
        _openBasePosition(alice, 8 ether);
        assertEq(strategy.healthFactorOf(alice), type(uint256).max);

        uint256 flash = 1 ether;
        bytes memory params = abi.encode(flash, _mintableFor(alice, flash));
        vm.prank(alice);
        strategy.supply(address(0), 0, params);

        uint256 hf = strategy.healthFactorOf(alice);
        assertLt(hf, type(uint256).max);
        assertGe(hf, MIN_HEALTH_FACTOR_WAD, "build must leave the position above the floor");
    }

    // =================================================================================
    // netWstethOf (caller-priced net exposure)
    // =================================================================================

    /// @dev wstETH price in WETH, 1e18-scaled — the wad counterpart to the mock's ray price so the
    /// caller-supplied figure agrees with the pool/adapter's notional oracle.
    uint256 internal constant WSTETH_PRICE_IN_WETH_WAD = 1.15e18;

    function test_NetWstethOf_EqualsGrossWhenNoDebt() public {
        _openBasePosition(alice, 4 ether);

        assertEq(strategy.debtWethOf(alice), 0, "base position carries no debt");
        assertEq(
            strategy.netWstethOf(alice, WSTETH_PRICE_IN_WETH_WAD),
            strategy.wstethOf(alice),
            "with no debt, net exposure is the whole gross collateral"
        );
    }

    function test_NetWstethOf_NetsOutDebtAtSuppliedPrice() public {
        _openBasePosition(alice, 4 ether);

        uint256 flash = 1 ether;
        bytes memory params = abi.encode(flash, _mintableFor(alice, flash));
        vm.prank(alice);
        strategy.supply(address(0), 0, params);

        uint256 gross = strategy.wstethOf(alice);
        uint256 debt = strategy.debtWethOf(alice);
        assertGt(debt, 0);

        uint256 debtInWsteth = Math.mulDiv(debt, 1e18, WSTETH_PRICE_IN_WETH_WAD, Math.Rounding.Ceil);
        assertEq(
            strategy.netWstethOf(alice, WSTETH_PRICE_IN_WETH_WAD),
            gross - debtInWsteth,
            "net is gross minus the debt priced back into wstETH"
        );
        assertLt(strategy.netWstethOf(alice, WSTETH_PRICE_IN_WETH_WAD), gross, "netting removes the borrowed leg");
    }

    /// @dev A price low enough that the debt outweighs the collateral must floor at zero, never
    /// underflow into a huge number.
    function test_NetWstethOf_FloorsAtZeroWhenUnderwater() public {
        _openBasePosition(alice, 4 ether);

        uint256 flash = 1 ether;
        bytes memory params = abi.encode(flash, _mintableFor(alice, flash));
        vm.prank(alice);
        strategy.supply(address(0), 0, params);

        // Price wstETH at 1 wei of WETH: any debt now dwarfs the collateral.
        assertEq(strategy.netWstethOf(alice, 1), 0, "underwater at this price reports zero, not negative");
    }

    function test_NetWstethOf_RevertOnZeroPrice() public {
        vm.expectRevert(abi.encodeWithSelector(AaveLeverageStrategy.ZeroArgument.selector, "_wethPerWstethWad"));
        strategy.netWstethOf(alice, 0);
    }

    // =================================================================================
    // previewUnwind (swap sizing helper)
    // =================================================================================

    function test_PreviewUnwind_ZeroFlashBorrowReturnsZeros() public view {
        (uint256 swap, uint256 minOut) = strategy.previewUnwind(0, WSTETH_PRICE_IN_WETH_WAD, 200);
        assertEq(swap, 0);
        assertEq(minOut, 0);
    }

    function test_PreviewUnwind_ComputesOwedFloorAndGrossedUpSwap() public view {
        uint256 flash = 3 ether;
        uint256 slippageBps = 200; // 2%

        uint256 premium = (flash * aavePool.FLASHLOAN_PREMIUM_TOTAL()) / 10_000;
        uint256 owed = flash + premium;
        uint256 effPrice = (WSTETH_PRICE_IN_WETH_WAD * (10_000 - slippageBps)) / 10_000;
        uint256 expectedSwap = Math.mulDiv(owed, 1e18, effPrice, Math.Rounding.Ceil);

        (uint256 swap, uint256 minOut) = strategy.previewUnwind(flash, WSTETH_PRICE_IN_WETH_WAD, slippageBps);

        assertEq(minOut, owed, "floor is exactly the flash loan owed (borrow + premium)");
        assertEq(swap, expectedSwap, "swap is owed grossed up for slippage, rounded up");
    }

    function test_PreviewUnwind_HigherSlippageDemandsMoreCollateral() public view {
        (uint256 tightSwap,) = strategy.previewUnwind(3 ether, WSTETH_PRICE_IN_WETH_WAD, 50);
        (uint256 looseSwap,) = strategy.previewUnwind(3 ether, WSTETH_PRICE_IN_WETH_WAD, 500);
        assertGt(looseSwap, tightSwap, "a wider slippage budget requires swapping more wstETH");
    }

    function test_PreviewUnwind_RevertOnZeroPrice() public {
        vm.expectRevert(abi.encodeWithSelector(AaveLeverageStrategy.ZeroArgument.selector, "_wethPerWstethWad"));
        strategy.previewUnwind(1 ether, 0, 200);
    }

    function test_PreviewUnwind_RevertWhenSlippageIsWholePercentOrMore() public {
        vm.expectRevert(abi.encodeWithSelector(AaveLeverageStrategy.SlippageTooHigh.selector, uint256(10_000)));
        strategy.previewUnwind(1 ether, WSTETH_PRICE_IN_WETH_WAD, 10_000);
    }

    /// @dev The whole point of the helper: its output must be directly usable as requestExitByWsteth's
    /// params to drive a real unwind, with no extra off-chain math. Full unwind — repay all debt,
    /// withdraw all collateral — using only previewUnwind's numbers.
    function test_PreviewUnwind_OutputDrivesAFullUnwind() public {
        _openBasePosition(alice, 4 ether);

        uint256 flash = 1 ether;
        bytes memory buildParams = abi.encode(flash, _mintableFor(alice, flash));
        vm.prank(alice);
        strategy.supply(address(0), 0, buildParams);

        uint256 debt = strategy.debtWethOf(alice);
        uint256 collateral = strategy.wstethOf(alice);
        assertGt(debt, 0);

        (uint256 swap, uint256 minOut) = strategy.previewUnwind(debt, WSTETH_PRICE_IN_WETH_WAD, 200);
        assertLe(swap, collateral, "helper must not ask to swap more than the collateral being withdrawn");

        bytes memory exitParams = abi.encode(debt, swap, minOut);
        vm.prank(alice);
        strategy.requestExitByWsteth(collateral, exitParams);

        assertEq(strategy.debtWethOf(alice), 0, "full unwind clears the debt");
        assertEq(strategy.wstethOf(alice), 0, "all collateral withdrawn from Aave");
        assertEq(wsteth.balanceOf(address(strategy)), 0, "strategy retains no wstETH");
        assertEq(weth.balanceOf(address(strategy)), 0, "strategy retains no WETH");
        assertGt(wsteth.balanceOf(_forwarderOf(alice)), 0, "unswapped remainder lands at the forwarder");
    }

    // =================================================================================
    // RECOVERY HELPERS
    // =================================================================================

    /// @dev Tokens can end up stranded at a forwarder (airdrops, dust from a partial unwind); the
    /// owning user must be able to sweep them out through the strategy.
    function test_SafeTransferERC20_SweepsFromTheCallersForwarder() public {
        MockERC20 stray = new MockERC20("Stray", "STRAY");
        address fwd = _forwarderOf(alice);
        stray.mint(fwd, 100 ether);

        address recipient = makeAddr("recipient");

        vm.prank(alice);
        strategy.safeTransferERC20(address(stray), recipient, 40 ether);

        assertEq(stray.balanceOf(recipient), 40 ether);
        assertEq(stray.balanceOf(fwd), 60 ether);
    }

    /// @dev Each caller only ever reaches their own forwarder, so bob cannot sweep alice's tokens.
    function test_SafeTransferERC20_CannotReachAnotherUsersForwarder() public {
        MockERC20 stray = new MockERC20("Stray", "STRAY");
        stray.mint(_forwarderOf(alice), 100 ether);

        vm.prank(bob);
        vm.expectRevert();
        strategy.safeTransferERC20(address(stray), bob, 100 ether);

        assertEq(stray.balanceOf(_forwarderOf(alice)), 100 ether, "alice's tokens must be untouched");
    }

    function test_SafeTransferERC20_RevertOnZeroArguments() public {
        MockERC20 stray = new MockERC20("Stray", "STRAY");
        address recipient = makeAddr("recipient");

        vm.startPrank(alice);

        vm.expectRevert(abi.encodeWithSelector(AaveLeverageStrategy.ZeroArgument.selector, "_token"));
        strategy.safeTransferERC20(address(0), recipient, 1);

        vm.expectRevert(abi.encodeWithSelector(AaveLeverageStrategy.ZeroArgument.selector, "_recipient"));
        strategy.safeTransferERC20(address(stray), address(0), 1);

        vm.expectRevert(abi.encodeWithSelector(AaveLeverageStrategy.ZeroArgument.selector, "_amount"));
        strategy.safeTransferERC20(address(stray), recipient, 0);

        vm.stopPrank();
    }

    function test_SafeTransferETH_SweepsFromTheCallersForwarder() public {
        address fwd = _forwarderOf(alice);
        vm.deal(fwd, 3 ether);

        address payable recipient = payable(makeAddr("recipient"));

        vm.prank(alice);
        strategy.safeTransferETH(recipient, 2 ether);

        assertEq(recipient.balance, 2 ether);
        assertEq(fwd.balance, 1 ether);
    }

    function test_SafeTransferETH_RevertOnZeroArguments() public {
        address recipient = makeAddr("recipient");

        vm.startPrank(alice);

        vm.expectRevert(abi.encodeWithSelector(AaveLeverageStrategy.ZeroArgument.selector, "_recipient"));
        strategy.safeTransferETH(address(0), 1);

        vm.expectRevert(abi.encodeWithSelector(AaveLeverageStrategy.ZeroArgument.selector, "_amount"));
        strategy.safeTransferETH(recipient, 0);

        vm.stopPrank();
    }

    function test_SafeTransferETH_RevertWhenForwarderHasNoBalance() public {
        vm.prank(alice);
        vm.expectRevert();
        strategy.safeTransferETH(makeAddr("recipient"), 1 ether);
    }
}
