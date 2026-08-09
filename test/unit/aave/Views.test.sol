// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {SetupAaveStrategy} from "./SetupAaveStrategy.sol";

contract AaveStrategyViewsTest is SetupAaveStrategy {
    // =================================================================================
    // EMPTY POSITION
    // =================================================================================

    /// @dev All views derive from the *predicted* forwarder address, so they must answer for a
    /// user whose forwarder has never been deployed rather than reverting.
    function test_Views_ReturnZeroBeforeAnyForwarderExists() public view {
        assertEq(_forwarderOf(alice).code.length, 0);

        assertEq(strategy.wstethOf(alice), 0);
        assertEq(strategy.stvOf(alice), 0);
        assertEq(strategy.mintedStethSharesOf(alice), 0);
    }

    function test_RemainingMintingCapacity_IsForwarderScoped() public view {
        uint256 viaStrategy = strategy.remainingMintingCapacitySharesOf(alice, 1 ether);
        uint256 viaPool = pool.remainingMintingCapacitySharesOf(_forwarderOf(alice), 1 ether);

        assertEq(viaStrategy, viaPool);
        assertGt(viaStrategy, 0);
    }

    // =================================================================================
    // POPULATED POSITION
    // =================================================================================

    function test_Views_TrackTheForwarderNotTheUser() public {
        uint256 wstethToMint = _mintableFor(alice, 1 ether);

        vm.prank(alice);
        uint256 stv = strategy.supply{value: 1 ether}(address(0), wstethToMint, "");

        address fwd = _forwarderOf(alice);

        assertEq(strategy.stvOf(alice), pool.balanceOf(fwd));
        assertEq(strategy.stvOf(alice), stv);
        assertEq(strategy.mintedStethSharesOf(alice), pool.mintedStethSharesOf(fwd));
        assertEq(strategy.wstethOf(alice), aToken.balanceOf(fwd));
    }

    /// @dev wstethOf reads the live aToken balance rather than a mint-time snapshot, precisely so
    /// accrued Aave interest shows up. Simulate accrual by minting extra aWSTETH to the forwarder.
    function test_WstethOf_ReflectsAccruedATokenInterest() public {
        uint256 wstethToMint = _mintableFor(alice, 1 ether);
        vm.prank(alice);
        strategy.supply{value: 1 ether}(address(0), wstethToMint, "");

        assertEq(strategy.wstethOf(alice), wstethToMint);

        uint256 interest = 0.1 ether;
        address fwd = _forwarderOf(alice);
        vm.prank(address(aavePool));
        aToken.mint(fwd, interest);

        assertEq(strategy.wstethOf(alice), wstethToMint + interest, "view must follow the live aToken balance");
    }

    function test_RemainingMintingCapacity_ShrinksAfterMinting() public {
        uint256 before = strategy.remainingMintingCapacitySharesOf(alice, 1 ether);

        vm.prank(alice);
        strategy.supply{value: 1 ether}(address(0), before, "");

        assertLt(
            strategy.remainingMintingCapacitySharesOf(alice, 0), before, "capacity should be consumed by the mint"
        );
    }

    function test_GetStrategyCallForwarderAddress_IsStableAndUnique() public view {
        assertEq(_forwarderOf(alice), address(strategy.getStrategyCallForwarderAddress(alice)));
        assertTrue(_forwarderOf(alice) != _forwarderOf(bob));
    }
}
