// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {MorphoLeverageStrategy} from "src/strategy/MorphoLeverageStrategy.sol";

import {SetupMorphoLeverageStrategy} from "./SetupMorphoLeverageStrategy.sol";

contract MorphoLeverageStrategyExitTest is SetupMorphoLeverageStrategy {
    function test_Exit_WithdrawsCollateralToForwarder() public {
        uint256 supplied = _openBasePosition(alice, 10 ether);
        address forwarder = _forwarderOf(alice);

        assertEq(strategy.wstethOf(alice), supplied);

        vm.prank(alice);
        strategy.requestExitByWsteth(supplied, "");

        assertEq(strategy.wstethOf(alice), 0, "collateral withdrawn from Morpho");
        assertEq(wsteth.balanceOf(forwarder), supplied, "raw wstETH returned to forwarder");
        assertEq(wsteth.balanceOf(address(strategy)), 0, "no wstETH left on strategy");
    }

    function test_Exit_PartialWithdraw() public {
        uint256 supplied = _openBasePosition(alice, 10 ether);
        uint256 half = supplied / 2;

        vm.prank(alice);
        strategy.requestExitByWsteth(half, "");

        assertEq(strategy.wstethOf(alice), supplied - half, "remaining collateral stays in Morpho");
        assertEq(wsteth.balanceOf(_forwarderOf(alice)), half);
    }

    function test_Exit_RevertWhenZero() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(MorphoLeverageStrategy.ZeroArgument.selector, "_wsteth"));
        strategy.requestExitByWsteth(0, "");
    }

    function test_Finalize_Succeeds() public {
        uint256 supplied = _openBasePosition(alice, 10 ether);

        vm.prank(alice);
        bytes32 requestId = strategy.requestExitByWsteth(supplied, "");

        vm.prank(alice);
        strategy.finalizeRequestExit(requestId);
    }

    function test_Finalize_RevertOnUnknownRequest() public {
        bytes32 bogus = keccak256("nope");
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(MorphoLeverageStrategy.ExitRequestNotFound.selector, bogus));
        strategy.finalizeRequestExit(bogus);
    }

    function test_Finalize_RevertWhenNotOwner() public {
        uint256 supplied = _openBasePosition(alice, 10 ether);
        vm.prank(alice);
        bytes32 requestId = strategy.requestExitByWsteth(supplied, "");

        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(MorphoLeverageStrategy.NotExitRequestOwner.selector, requestId, bob));
        strategy.finalizeRequestExit(requestId);
    }

    function test_Finalize_IsIdempotencyGuarded() public {
        uint256 supplied = _openBasePosition(alice, 10 ether);
        vm.prank(alice);
        bytes32 requestId = strategy.requestExitByWsteth(supplied, "");

        vm.prank(alice);
        strategy.finalizeRequestExit(requestId);

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(MorphoLeverageStrategy.ExitRequestAlreadyFinalized.selector, requestId));
        strategy.finalizeRequestExit(requestId);
    }

    function test_BurnWsteth_ReducesMintedShares() public {
        uint256 supplied = _openBasePosition(alice, 10 ether);
        vm.prank(alice);
        strategy.requestExitByWsteth(supplied, "");

        uint256 mintedBefore = strategy.mintedStethSharesOf(alice);
        assertGt(mintedBefore, 0);

        vm.prank(alice);
        strategy.burnWsteth(supplied);

        assertLt(strategy.mintedStethSharesOf(alice), mintedBefore, "burning wstETH reduces minted stETH shares");
        assertEq(wsteth.balanceOf(_forwarderOf(alice)), 0, "wstETH consumed by burn");
    }
}
