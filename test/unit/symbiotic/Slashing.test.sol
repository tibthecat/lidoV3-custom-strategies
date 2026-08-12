// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {SymbioticStrategy} from "src/strategy/SymbioticStrategy.sol";

import {SetupSymbioticStrategy} from "./SetupSymbioticStrategy.sol";

/// @notice The risk story that makes this strategy unlike every other one: a network can slash the
/// pledged collateral, destroying principal, while the pool's minted-stETH-share debt is untouched.
/// These tests pin the observable consequences — a non-monotonic wstethOf, an under-collateralized
/// position that can no longer fully repay its debt, and the shortfall being surfaced, not hidden.
contract SymbioticStrategySlashingTest is SetupSymbioticStrategy {
    uint256 public aliceWsteth;

    function setUp() public override {
        super.setUp();

        aliceWsteth = _mintableFor(alice, 1 ether);
        vm.prank(alice);
        strategy.supply{value: 1 ether}(address(0), aliceWsteth, "");
    }

    /// @dev wstethOf is the first non-monotonic position view in the repo: slashing reduces it with no
    /// action from the user. Downstream consumers must not assume it only grows.
    function test_Slash_wstethOfIsNonMonotonic() public {
        assertEq(strategy.wstethOf(alice), aliceWsteth, "full position before slash");

        uint256 slashAmount = aliceWsteth / 4;
        symbioticVault.slash(_forwarderOf(alice), slashAmount);

        assertEq(strategy.wstethOf(alice), aliceWsteth - slashAmount, "wstethOf dropped after slash");
        assertLt(strategy.wstethOf(alice), aliceWsteth, "position decreased without the user acting");
    }

    /// @dev maxSlashableOf reports the full remaining position — in V1 a network can, in the limit,
    /// slash all of it, so the honest worst case is the whole active balance.
    function test_MaxSlashableOf_TracksActivePosition() public {
        assertEq(strategy.maxSlashableOf(alice), aliceWsteth);

        uint256 slashAmount = aliceWsteth / 3;
        symbioticVault.slash(_forwarderOf(alice), slashAmount);

        assertEq(strategy.maxSlashableOf(alice), aliceWsteth - slashAmount, "worst case follows the shrunken position");
    }

    /// @dev THE test that matters most (proposal 05): after a slash the minted debt outweighs the
    /// redeemable position, so a full-amount exit-then-burn is impossible and the shortfall lands on
    /// stv principal. The pool debt stays denominated in the originally-minted shares.
    function test_Slash_FullDebtCannotBeRepaid() public {
        uint256 mintedDebt = strategy.mintedStethSharesOf(alice);
        assertGt(mintedDebt, 0);

        uint256 slashAmount = aliceWsteth / 4;
        symbioticVault.slash(_forwarderOf(alice), slashAmount);

        // Debt is unchanged by slashing — it is still the full minted amount.
        assertEq(strategy.mintedStethSharesOf(alice), mintedDebt, "slashing does not reduce the pool debt");

        // The full minted amount can no longer even be queued for withdrawal — the vault caps at the
        // (now smaller) active balance.
        vm.prank(alice);
        vm.expectRevert();
        strategy.requestExitByWsteth(aliceWsteth, "");

        // Exit the entire surviving position and claim it.
        uint256 survivable = strategy.wstethOf(alice);
        vm.prank(alice);
        bytes32 requestId = strategy.requestExitByWsteth(survivable, "");
        _advanceEpochs(2);
        vm.prank(alice);
        strategy.finalizeRequestExit(requestId);

        // Everything the user could recover is strictly less than what they owe: the difference is a
        // principal loss the strategy cannot make whole.
        uint256 recovered = wsteth.balanceOf(_forwarderOf(alice));
        assertEq(recovered, aliceWsteth - slashAmount, "recovered only the un-slashed portion");
        assertLt(recovered, mintedDebt, "cannot fully repay minted debt from strategy proceeds");
    }

    /// @dev If a position is slashed after the withdrawal is already queued, the queued bucket in this
    /// mock is untouched — slashing hits the *active* balance. This documents that the risk window is
    /// while funds are active, and that a matured claim still settles to the requested amount here.
    function test_Slash_AfterWithdrawQueued_DoesNotShortTheClaim() public {
        vm.prank(alice);
        bytes32 requestId = strategy.requestExitByWsteth(aliceWsteth, "");

        // Position is now queued; there is no active balance left to slash.
        assertEq(strategy.wstethOf(alice), 0);
        symbioticVault.slash(_forwarderOf(alice), aliceWsteth); // no-op: nothing active

        _advanceEpochs(2);
        vm.prank(alice);
        strategy.finalizeRequestExit(requestId);

        assertEq(wsteth.balanceOf(_forwarderOf(alice)), aliceWsteth, "queued withdrawal claims in full");
    }

    /// @dev When a claim settles for less than the request was queued for, SymbioticExitShortfall is
    /// emitted so the loss is observable rather than silent. We force this by slashing the vault's
    /// backing after the bucket exists (the vault can no longer fund the full claim).
    function test_Finalize_EmitsShortfallWhenClaimSettlesShort() public {
        // Give the position a genuine active-balance slash first, then exit the survivable part, then
        // slash the *queued* backing directly to force a short settlement.
        uint256 slashAmount = aliceWsteth / 5;

        vm.prank(alice);
        bytes32 requestId = strategy.requestExitByWsteth(aliceWsteth, "");

        // Directly reduce the vault's ability to pay this matured bucket, simulating a slash that lands
        // on withdrawing collateral. (Test hook shortcut: burn from the queued withdrawal accounting.)
        symbioticVault.slashWithdrawal(_forwarderOf(alice), symbioticVault.currentEpoch() + 1, slashAmount);

        _advanceEpochs(2);

        vm.expectEmit(true, false, false, true);
        emit SymbioticStrategy.SymbioticExitShortfall(alice, requestId, aliceWsteth, aliceWsteth - slashAmount);

        vm.prank(alice);
        strategy.finalizeRequestExit(requestId);

        assertEq(wsteth.balanceOf(_forwarderOf(alice)), aliceWsteth - slashAmount, "claimed the reduced amount");
    }
}
