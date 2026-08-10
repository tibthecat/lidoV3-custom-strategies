// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";

import {MorphoLeverageStrategy} from "src/strategy/MorphoLeverageStrategy.sol";

import {SetupMorphoLeverageStrategy} from "./SetupMorphoLeverageStrategy.sol";

contract MorphoLeverageStrategySupplyTest is SetupMorphoLeverageStrategy {
    function test_Supply_MintsAndSuppliesCollateral() public {
        uint256 mintable = _mintableFor(alice, 10 ether);

        vm.prank(alice);
        uint256 stv = strategy.supply{value: 10 ether}(address(0), mintable, "");

        assertGt(stv, 0, "should mint stv for the ETH deposit");
        assertEq(strategy.wstethOf(alice), mintable, "collateral should equal minted wstETH");
        // Custody stays in the forwarder in the supply-only path; the strategy holds nothing.
        assertEq(wsteth.balanceOf(address(strategy)), 0, "no wstETH on strategy");
        assertEq(wsteth.balanceOf(_forwarderOf(alice)), 0, "wstETH moved into Morpho, not left at forwarder");
    }

    function test_Supply_WithoutMintOnlyDepositsEth() public {
        vm.prank(alice);
        uint256 stv = strategy.supply{value: 5 ether}(address(0), 0, "");

        assertGt(stv, 0);
        assertEq(strategy.wstethOf(alice), 0, "no collateral supplied when wstethToMint == 0");
        assertEq(strategy.stvOf(alice), stv);
    }

    /// @dev Morpho collateral is a raw balance (it does not rebase like an aToken), so wstethOf just
    /// tracks the live position across successive supplies.
    function test_Supply_WstethOfTracksSuccessiveSupplies() public {
        uint256 first = _mintableFor(alice, 4 ether);
        vm.prank(alice);
        strategy.supply{value: 4 ether}(address(0), first, "");
        assertEq(strategy.wstethOf(alice), first);

        uint256 second = _mintableFor(alice, 6 ether);
        vm.prank(alice);
        strategy.supply{value: 6 ether}(address(0), second, "");
        assertEq(strategy.wstethOf(alice), first + second, "collateral accumulates");
    }

    function test_Supply_RevertWhenNothingProvided() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(MorphoLeverageStrategy.ZeroArgument.selector, "msg.value and wstethToMint"));
        strategy.supply(address(0), 0, "");
    }

    function test_Supply_RevertWhenPaused() public {
        vm.prank(owner);
        strategy.pauseSupply();

        uint256 mintable = _mintableFor(alice, 10 ether);
        vm.prank(alice);
        vm.expectRevert(MorphoLeverageStrategy.SupplyFailed.selector);
        strategy.supply{value: 10 ether}(address(0), mintable, "");
    }

    /// @dev A strategy straight out of initialize() is paused on the proxy, so supply reverts until
    /// the timelock grants the resume role and resumes.
    function test_Supply_RevertWhenFreshlyInitialized() public {
        MorphoLeverageStrategy fresh = _deployStrategy(false, MIN_HEALTH_FACTOR_WAD);
        assertTrue(fresh.isFeaturePaused(fresh.SUPPLY_FEATURE()));

        vm.prank(alice);
        vm.expectRevert(MorphoLeverageStrategy.SupplyFailed.selector);
        fresh.supply{value: 1 ether}(address(0), 0, "");
    }

    function test_Supply_RevertWhenNotAllowListed() public {
        MorphoLeverageStrategy gated = _deployStrategy(true, MIN_HEALTH_FACTOR_WAD);
        vm.prank(owner);
        gated.resumeSupply();

        vm.prank(alice);
        vm.expectRevert(MorphoLeverageStrategy.SupplyFailed.selector);
        gated.supply{value: 1 ether}(address(0), 0, "");
    }

    function test_Supply_SucceedsWhenAllowListed() public {
        MorphoLeverageStrategy gated = _deployStrategy(true, MIN_HEALTH_FACTOR_WAD);
        vm.startPrank(owner);
        gated.resumeSupply();
        gated.addToAllowList(alice);
        vm.stopPrank();

        vm.prank(alice);
        uint256 stv = gated.supply{value: 1 ether}(address(0), 0, "");
        assertGt(stv, 0);
    }

    function test_PauseResume_RoleGating() public {
        bytes32 pauseRole = strategy.SUPPLY_PAUSE_ROLE();
        bytes32 resumeRole = strategy.SUPPLY_RESUME_ROLE();

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, alice, pauseRole));
        strategy.pauseSupply();

        vm.prank(owner);
        strategy.pauseSupply();

        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, alice, resumeRole)
        );
        strategy.resumeSupply();
    }
}
