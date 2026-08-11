// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {MorphoLeverageStrategy} from "src/strategy/MorphoLeverageStrategy.sol";

import {SetupMorphoLeverageStrategy} from "./SetupMorphoLeverageStrategy.sol";

contract MorphoLeverageStrategyLeverageTest is SetupMorphoLeverageStrategy {
    function setUp() public override {
        super.setUp();
        // Leverage ships paused independently of supply; resume it for these tests.
        bytes32 resumeRole = strategy.LEVERAGE_RESUME_ROLE();
        vm.startPrank(owner);
        strategy.grantRole(resumeRole, owner);
        strategy.resumeLeverage();
        vm.stopPrank();
    }

    function _defaultParams(uint256 borrowWeth, uint256 wstethToMintFromBorrow, uint256 minCollateralAfter)
        internal
        view
        returns (MorphoLeverageStrategy.LeverageParams memory)
    {
        return MorphoLeverageStrategy.LeverageParams({
            borrowWeth: borrowWeth,
            wstethToMintFromBorrow: wstethToMintFromBorrow,
            wstethToSwap: 0,
            minSwapOut: 0,
            minCollateralAfter: minCollateralAfter,
            maxDebtAfter: borrowWeth,
            deadline: block.timestamp
        });
    }

    /// @dev Builds leverage on top of an existing base position: borrow `borrowWeth`, mint the
    /// capacity that unlocks, supply it as extra collateral.
    function _build(address user, uint256 borrowWeth)
        internal
        returns (uint256 baseCollateral, uint256 leveredWsteth)
    {
        baseCollateral = _openBasePosition(user, 10 ether);
        leveredWsteth = _mintableFor(user, borrowWeth);

        MorphoLeverageStrategy.LeverageParams memory p =
            _defaultParams(borrowWeth, leveredWsteth, baseCollateral + leveredWsteth);
        vm.prank(user);
        strategy.supplyLeveraged(address(0), 0, p);
    }

    function test_Build_OpensLeveredPosition() public {
        (uint256 base, uint256 levered) = _build(alice, 20 ether);

        assertEq(strategy.wstethOf(alice), base + levered, "collateral = base + levered");
        assertEq(strategy.debtWethOf(alice), 20 ether, "debt equals borrow");
        _assertNoResidue();
    }

    function test_Build_AtSeveralMultiples() public {
        uint256[3] memory borrows = [uint256(5 ether), 10 ether, 15 ether];
        address[3] memory users = [alice, bob, makeAddr("carol")];
        for (uint256 i = 0; i < borrows.length; i++) {
            vm.deal(users[i], 1000 ether);
            (uint256 base, uint256 levered) = _build(users[i], borrows[i]);
            assertEq(strategy.wstethOf(users[i]), base + levered);
            assertEq(strategy.debtWethOf(users[i]), borrows[i]);
        }
    }

    function test_Build_HealthFactorAboveOne() public {
        _build(alice, 20 ether);
        uint256 hf = strategy.healthFactorOf(alice);
        assertGt(hf, 1e18, "levered position should be healthy");
        assertLt(hf, type(uint256).max);
    }

    function test_Build_RevertWhenExceedsMintingCapacity() public {
        uint256 base = _openBasePosition(alice, 10 ether);
        uint256 capacity = _mintableFor(alice, 20 ether);

        // Ask to mint more than the pool will allow against the borrowed ETH.
        MorphoLeverageStrategy.LeverageParams memory p = _defaultParams(20 ether, capacity + 1 ether, base);
        vm.prank(alice);
        vm.expectRevert();
        strategy.supplyLeveraged(address(0), 0, p);
    }

    function test_Build_RevertWhenCollateralBelowMin() public {
        uint256 base = _openBasePosition(alice, 10 ether);
        uint256 levered = _mintableFor(alice, 20 ether);

        MorphoLeverageStrategy.LeverageParams memory p = _defaultParams(20 ether, levered, base + levered + 1);
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(
                MorphoLeverageStrategy.CollateralBelowMin.selector, base + levered, base + levered + 1
            )
        );
        strategy.supplyLeveraged(address(0), 0, p);
    }

    function test_Build_RevertWhenDebtAboveMax() public {
        uint256 base = _openBasePosition(alice, 10 ether);
        uint256 levered = _mintableFor(alice, 20 ether);

        MorphoLeverageStrategy.LeverageParams memory p = _defaultParams(20 ether, levered, base + levered);
        p.maxDebtAfter = 20 ether - 1;
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(MorphoLeverageStrategy.DebtAboveMax.selector, 20 ether, 20 ether - 1));
        strategy.supplyLeveraged(address(0), 0, p);
    }

    function test_Build_RevertWhenDeadlinePassed() public {
        _openBasePosition(alice, 10 ether);
        uint256 levered = _mintableFor(alice, 20 ether);
        MorphoLeverageStrategy.LeverageParams memory p = _defaultParams(20 ether, levered, 0);
        p.deadline = block.timestamp - 1;
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(MorphoLeverageStrategy.DeadlinePassed.selector, block.timestamp - 1));
        strategy.supplyLeveraged(address(0), 0, p);
    }

    function test_Build_RevertWhenLeveragePaused() public {
        vm.prank(owner);
        strategy.pauseLeverage();

        _openBasePosition(alice, 10 ether);
        uint256 levered = _mintableFor(alice, 20 ether);
        MorphoLeverageStrategy.LeverageParams memory p = _defaultParams(20 ether, levered, 0);
        vm.prank(alice);
        vm.expectRevert(); // FeaturePauseEnforced(LEVERAGE_FEATURE)
        strategy.supplyLeveraged(address(0), 0, p);
    }

    function test_Build_AuthorizesForwarderExactlyOnce() public {
        address forwarder = _forwarderOf(alice);

        _build(alice, 10 ether);
        assertEq(morpho.authorizationCallCount(forwarder), 1, "authorized on first build");
        assertTrue(morpho.isAuthorized(forwarder, address(strategy)));

        // Second build must NOT call setAuthorization again.
        uint256 levered = _mintableFor(alice, 5 ether);
        MorphoLeverageStrategy.LeverageParams memory p =
            _defaultParams(5 ether, levered, strategy.wstethOf(alice) + levered);
        p.maxDebtAfter = strategy.debtWethOf(alice) + 5 ether;
        vm.prank(alice);
        strategy.supplyLeveraged(address(0), 0, p);

        assertEq(morpho.authorizationCallCount(forwarder), 1, "not authorized again on second build");
    }

    // =================================================================================
    // UNWIND
    // =================================================================================

    /// @dev wstETH to swap to cover `weth` of debt at the mock adapter's price, grossed up for fee.
    function _wstethToCover(uint256 weth) internal view returns (uint256) {
        return (weth * 1e27 / WSTETH_PRICE_IN_WETH_RAY) * 102 / 100;
    }

    function test_Unwind_FullRepayClosesDebt() public {
        (uint256 base, uint256 levered) = _build(alice, 20 ether);
        address forwarder = _forwarderOf(alice);

        uint256 swap = _wstethToCover(20 ether);
        MorphoLeverageStrategy.LeverageParams memory p = MorphoLeverageStrategy.LeverageParams({
            borrowWeth: 20 ether,
            wstethToMintFromBorrow: 0,
            wstethToSwap: swap,
            minSwapOut: 20 ether,
            minCollateralAfter: 0,
            maxDebtAfter: 0,
            deadline: block.timestamp
        });

        vm.prank(alice);
        strategy.unwind(swap, p);

        assertEq(strategy.debtWethOf(alice), 0, "debt fully repaid");
        assertEq(strategy.wstethOf(alice), base + levered - swap, "collateral reduced by withdrawn amount");
        assertGt(weth.balanceOf(forwarder), 0, "over-recovered WETH swept to forwarder");
        _assertNoResidue();
    }

    function test_Unwind_LeavesUnswappedWstethAtForwarder() public {
        _build(alice, 20 ether);
        address forwarder = _forwarderOf(alice);

        // Withdraw the whole collateral but swap only enough to cover the repay; the rest comes back
        // to the forwarder as raw wstETH.
        uint256 collateral = strategy.wstethOf(alice);
        uint256 swap = _wstethToCover(20 ether);
        MorphoLeverageStrategy.LeverageParams memory p = MorphoLeverageStrategy.LeverageParams({
            borrowWeth: 20 ether,
            wstethToMintFromBorrow: 0,
            wstethToSwap: swap,
            minSwapOut: 20 ether,
            minCollateralAfter: 0,
            maxDebtAfter: 0,
            deadline: block.timestamp
        });

        vm.prank(alice);
        strategy.unwind(collateral, p);

        assertEq(wsteth.balanceOf(forwarder), collateral - swap, "un-swapped wstETH returned to forwarder");
        assertEq(strategy.wstethOf(alice), 0, "all collateral withdrawn");
        _assertNoResidue();
    }

    function test_Unwind_CloseAllBySharesFullyClears() public {
        (uint256 base, uint256 levered) = _build(alice, 20 ether);
        uint256 collateral = strategy.wstethOf(alice);
        uint256 debt = strategy.debtWethOf(alice);
        assertEq(debt, 20 ether);
        assertEq(collateral, base + levered);

        uint256 swap = _wstethToCover(debt);
        MorphoLeverageStrategy.LeverageParams memory p = MorphoLeverageStrategy.LeverageParams({
            borrowWeth: type(uint256).max, // close-all sentinel: repay the full position by shares
            wstethToMintFromBorrow: 0,
            wstethToSwap: swap,
            minSwapOut: debt,
            minCollateralAfter: 0,
            maxDebtAfter: 0,
            deadline: block.timestamp
        });

        vm.prank(alice);
        strategy.unwind(collateral, p);

        assertEq(strategy.debtWethOf(alice), 0, "debt fully closed");
        assertEq(strategy.wstethOf(alice), 0, "all collateral withdrawn");
        assertEq(wsteth.balanceOf(_forwarderOf(alice)), collateral - swap, "un-swapped wstETH returned");
        _assertNoResidue();
    }

    function test_Unwind_CloseAllRevertsWhenNoDebt() public {
        // A base (unlevered) position has no debt; close-all has nothing to repay.
        _openBasePosition(alice, 10 ether);
        MorphoLeverageStrategy.LeverageParams memory p;
        p.borrowWeth = type(uint256).max;
        p.deadline = block.timestamp;
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(MorphoLeverageStrategy.ZeroArgument.selector, "borrowShares"));
        strategy.unwind(1 ether, p);
    }

    function test_Unwind_RevertOnSlippageFloor() public {
        _build(alice, 20 ether);

        uint256 swap = _wstethToCover(20 ether);
        MorphoLeverageStrategy.LeverageParams memory p = MorphoLeverageStrategy.LeverageParams({
            borrowWeth: 20 ether,
            wstethToMintFromBorrow: 0,
            wstethToSwap: swap,
            minSwapOut: 100 ether, // unreachable
            minCollateralAfter: 0,
            maxDebtAfter: 0,
            deadline: block.timestamp
        });

        vm.prank(alice);
        vm.expectRevert(); // MockSwapAdapter.SlippageExceeded
        strategy.unwind(swap, p);
    }

    function test_Unwind_RevertWhenSwapExceedsWithdraw() public {
        _build(alice, 20 ether);
        MorphoLeverageStrategy.LeverageParams memory p = MorphoLeverageStrategy.LeverageParams({
            borrowWeth: 20 ether,
            wstethToMintFromBorrow: 0,
            wstethToSwap: 10 ether,
            minSwapOut: 0,
            minCollateralAfter: 0,
            maxDebtAfter: 0,
            deadline: block.timestamp
        });
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(MorphoLeverageStrategy.SwapExceedsWithdraw.selector, 10 ether, 5 ether));
        strategy.unwind(5 ether, p);
    }

    function test_Unwind_NotGatedByLeveragePause() public {
        (uint256 base, uint256 levered) = _build(alice, 20 ether);

        // Kill leverage — unwinding must still work so users can deleverage in a crisis.
        vm.prank(owner);
        strategy.pauseLeverage();

        uint256 swap = _wstethToCover(20 ether);
        MorphoLeverageStrategy.LeverageParams memory p = MorphoLeverageStrategy.LeverageParams({
            borrowWeth: 20 ether,
            wstethToMintFromBorrow: 0,
            wstethToSwap: swap,
            minSwapOut: 20 ether,
            minCollateralAfter: 0,
            maxDebtAfter: 0,
            deadline: block.timestamp
        });
        vm.prank(alice);
        strategy.unwind(swap, p);

        assertEq(strategy.debtWethOf(alice), 0);
        assertEq(strategy.wstethOf(alice), base + levered - swap);
    }

    function _assertNoResidue() internal view {
        assertEq(wsteth.balanceOf(address(strategy)), 0, "no wstETH on strategy");
        assertEq(weth.balanceOf(address(strategy)), 0, "no WETH on strategy");
    }
}
