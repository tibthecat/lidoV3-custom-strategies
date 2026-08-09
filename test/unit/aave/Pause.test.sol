// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";

import {AaveStrategy} from "src/strategy/AaveStrategy.sol";
import {FeaturePausable} from "src/utils/FeaturePausable.sol";

import {SetupAaveStrategy} from "./SetupAaveStrategy.sol";

contract AaveStrategyPauseTest is SetupAaveStrategy {
    address public stranger;

    /// @dev Cached because reading them inline inside a `vm.prank`-ed statement would consume the
    /// prank on the getter call instead of the call under test.
    bytes32 public supplyFeature;
    bytes32 public pauseRole;
    bytes32 public resumeRole;

    function setUp() public override {
        super.setUp();
        stranger = makeAddr("stranger");

        supplyFeature = strategy.SUPPLY_FEATURE();
        pauseRole = strategy.SUPPLY_PAUSE_ROLE();
        resumeRole = strategy.SUPPLY_RESUME_ROLE();
    }

    // =================================================================================
    // PAUSE
    // =================================================================================

    function test_PauseSupply_BlocksSupply() public {
        vm.prank(owner);
        strategy.pauseSupply();

        assertTrue(strategy.isFeaturePaused(supplyFeature));

        vm.prank(alice);
        vm.expectRevert(AaveStrategy.SupplyFailed.selector);
        strategy.supply{value: 1 ether}(address(0), 0, "");
    }

    function test_PauseSupply_RevertWithoutRole() public {
        vm.prank(stranger);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, pauseRole)
        );
        strategy.pauseSupply();
    }

    function test_PauseSupply_RevertWhenAlreadyPaused() public {
        vm.startPrank(owner);
        strategy.pauseSupply();

        vm.expectRevert(abi.encodeWithSelector(FeaturePausable.FeaturePauseEnforced.selector, supplyFeature));
        strategy.pauseSupply();
        vm.stopPrank();
    }

    // =================================================================================
    // RESUME
    // =================================================================================

    function test_ResumeSupply_RestoresSupply() public {
        vm.startPrank(owner);
        strategy.pauseSupply();
        strategy.resumeSupply();
        vm.stopPrank();

        assertFalse(strategy.isFeaturePaused(supplyFeature));
        assertTrue(strategy.previewSupply(alice));

        vm.prank(alice);
        uint256 stv = strategy.supply{value: 1 ether}(address(0), 0, "");
        assertGt(stv, 0);
    }

    function test_ResumeSupply_RevertWithoutRole() public {
        vm.prank(owner);
        strategy.pauseSupply();

        vm.prank(stranger);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, resumeRole)
        );
        strategy.resumeSupply();
    }

    function test_ResumeSupply_RevertWhenNotPaused() public {
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(FeaturePausable.FeaturePauseExpected.selector, supplyFeature));
        strategy.resumeSupply();
    }

    /// @dev Pausing supply must not strand an existing position: exiting stays available.
    function test_PauseSupply_DoesNotBlockExit() public {
        uint256 wstethToMint = _mintableFor(alice, 1 ether);
        vm.prank(alice);
        strategy.supply{value: 1 ether}(address(0), wstethToMint, "");

        vm.prank(owner);
        strategy.pauseSupply();

        vm.prank(alice);
        bytes32 requestId = strategy.requestExitByWsteth(wstethToMint, "");

        assertTrue(requestId != bytes32(0));
        assertEq(strategy.wstethOf(alice), 0, "exit should still withdraw from Aave while paused");
    }

    /// @dev SUPPLY_PAUSE_ROLE and SUPPLY_RESUME_ROLE are distinct: an emergency committee holding
    /// only the pause role must not be able to unpause itself.
    function test_PauseAndResumeRolesAreSeparate() public {
        address pauser = makeAddr("pauser");

        vm.prank(owner);
        strategy.grantRole(pauseRole, pauser);

        vm.prank(pauser);
        strategy.pauseSupply();

        vm.prank(pauser);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, pauser, resumeRole)
        );
        strategy.resumeSupply();
    }
}
