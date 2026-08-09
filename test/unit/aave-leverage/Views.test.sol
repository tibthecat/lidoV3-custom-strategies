// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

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
