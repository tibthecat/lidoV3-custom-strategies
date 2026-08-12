// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";

import {FeaturePausable} from "src/utils/FeaturePausable.sol";
import {SymbioticStrategy} from "src/strategy/SymbioticStrategy.sol";

import {SetupSymbioticStrategy} from "./SetupSymbioticStrategy.sol";

contract SymbioticStrategyPauseTest is SetupSymbioticStrategy {
    address public stranger;

    /// @dev Cached because reading them inline inside a `vm.prank`-ed statement would consume the
    /// prank on the getter call instead of the call under test.
    bytes32 public supplyFeature;
    bytes32 public supplyPauseRole;
    bytes32 public supplyResumeRole;
    bytes32 public withdrawFeature;
    bytes32 public withdrawPauseRole;
    bytes32 public withdrawResumeRole;

    function setUp() public override {
        super.setUp();
        stranger = makeAddr("stranger");

        supplyFeature = strategy.SUPPLY_FEATURE();
        supplyPauseRole = strategy.SUPPLY_PAUSE_ROLE();
        supplyResumeRole = strategy.SUPPLY_RESUME_ROLE();
        withdrawFeature = strategy.WITHDRAW_FEATURE();
        withdrawPauseRole = strategy.WITHDRAW_PAUSE_ROLE();
        withdrawResumeRole = strategy.WITHDRAW_RESUME_ROLE();
    }

    // =================================================================================
    // SUPPLY PAUSE / RESUME
    // =================================================================================

    function test_PauseSupply_BlocksSupply() public {
        vm.prank(owner);
        strategy.pauseSupply();

        assertTrue(strategy.isFeaturePaused(supplyFeature));

        vm.prank(alice);
        vm.expectRevert(SymbioticStrategy.SupplyFailed.selector);
        strategy.supply{value: 1 ether}(address(0), 0, "");
    }

    function test_PauseSupply_RevertWithoutRole() public {
        vm.prank(stranger);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, supplyPauseRole)
        );
        strategy.pauseSupply();
    }

    function test_ResumeSupply_RestoresSupply() public {
        vm.startPrank(owner);
        strategy.pauseSupply();
        strategy.resumeSupply();
        vm.stopPrank();

        assertFalse(strategy.isFeaturePaused(supplyFeature));

        vm.prank(alice);
        uint256 stv = strategy.supply{value: 1 ether}(address(0), 0, "");
        assertGt(stv, 0);
    }

    function test_ResumeSupply_RevertWithoutRole() public {
        vm.prank(owner);
        strategy.pauseSupply();

        vm.prank(stranger);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, supplyResumeRole)
        );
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
        assertTrue(requestId != bytes32(0), "exit should still be requestable while supply is paused");
    }

    // =================================================================================
    // WITHDRAW (EXIT) PAUSE / RESUME
    // =================================================================================

    function test_PauseExit_BlocksRequestExit() public {
        uint256 wstethToMint = _mintableFor(alice, 1 ether);
        vm.prank(alice);
        strategy.supply{value: 1 ether}(address(0), wstethToMint, "");

        vm.prank(owner);
        strategy.pauseExit();

        assertTrue(strategy.isFeaturePaused(withdrawFeature));

        vm.prank(alice);
        vm.expectRevert(SymbioticStrategy.ExitPaused.selector);
        strategy.requestExitByWsteth(wstethToMint, "");
    }

    function test_PauseExit_RevertWithoutRole() public {
        vm.prank(stranger);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, withdrawPauseRole)
        );
        strategy.pauseExit();
    }

    function test_ResumeExit_RestoresRequestExit() public {
        uint256 wstethToMint = _mintableFor(alice, 1 ether);
        vm.prank(alice);
        strategy.supply{value: 1 ether}(address(0), wstethToMint, "");

        vm.startPrank(owner);
        strategy.pauseExit();
        strategy.resumeExit();
        vm.stopPrank();

        assertFalse(strategy.isFeaturePaused(withdrawFeature));

        vm.prank(alice);
        bytes32 requestId = strategy.requestExitByWsteth(wstethToMint, "");
        assertTrue(requestId != bytes32(0));
    }

    /// @dev Critical: pausing exit-requests must NEVER trap an already-queued withdrawal. A user with
    /// a matured bucket can always finalize even while the exit feature is paused.
    function test_PauseExit_DoesNotBlockFinalize() public {
        uint256 wstethToMint = _mintableFor(alice, 1 ether);
        vm.prank(alice);
        strategy.supply{value: 1 ether}(address(0), wstethToMint, "");

        vm.prank(alice);
        bytes32 requestId = strategy.requestExitByWsteth(wstethToMint, "");

        vm.prank(owner);
        strategy.pauseExit();

        _advanceEpochs(2);
        vm.prank(alice);
        strategy.finalizeRequestExit(requestId);

        assertEq(wsteth.balanceOf(_forwarderOf(alice)), wstethToMint, "finalize must work while exit is paused");
    }

    // =================================================================================
    // ROLE SEPARATION
    // =================================================================================

    /// @dev Pause and resume are distinct roles for each feature: an emergency committee holding only
    /// the pause role must not be able to unpause itself.
    function test_SupplyPauseAndResumeRolesAreSeparate() public {
        address pauser = makeAddr("pauser");

        vm.prank(owner);
        strategy.grantRole(supplyPauseRole, pauser);

        vm.prank(pauser);
        strategy.pauseSupply();

        vm.prank(pauser);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, pauser, supplyResumeRole)
        );
        strategy.resumeSupply();
    }

    function test_ExitPauseAndResumeRolesAreSeparate() public {
        address pauser = makeAddr("pauser");

        vm.prank(owner);
        strategy.grantRole(withdrawPauseRole, pauser);

        vm.prank(pauser);
        strategy.pauseExit();

        vm.prank(pauser);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, pauser, withdrawResumeRole)
        );
        strategy.resumeExit();
    }
}
