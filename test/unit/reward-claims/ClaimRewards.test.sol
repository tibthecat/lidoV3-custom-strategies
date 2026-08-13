// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {IAavePool} from "src/interfaces/aave/IAavePool.sol";
import {Call} from "src/interfaces/lending/ILendingVenueAdapter.sol";
import {RewardClaimable} from "src/strategy/RewardClaimable.sol";

import {MockRewardDistributor} from "./MockRewardDistributor.sol";
import {SetupRewardClaims} from "./SetupRewardClaims.sol";

contract RewardClaimsTest is SetupRewardClaims {
    // ================================================================================
    // HAPPY PATH
    // ================================================================================

    function test_ClaimRewards_SweepsToUserNotForwarderOrStrategy() public {
        _allowStandardClaim();
        _supplyToVenue(alice, 10 ether, VENUE_AAVE);

        address fwd = _forwarderOf(alice);

        // Anyone may trigger the claim; the proceeds go to alice regardless.
        vm.prank(bob);
        strategy.claimRewards(alice, _claimCallsTo(address(distributor), REWARD_AMOUNT), _oneToken(address(rewardToken)));

        assertEq(rewardToken.balanceOf(alice), REWARD_AMOUNT, "rewards land at the user");
        assertEq(rewardToken.balanceOf(fwd), 0, "nothing is left at the forwarder");
        assertEq(rewardToken.balanceOf(address(strategy)), 0, "nothing is retained by the strategy");
    }

    function test_ClaimRewards_EmitsPerToken() public {
        _allowStandardClaim();
        _supplyToVenue(alice, 10 ether, VENUE_AAVE);

        vm.expectEmit(true, true, true, true, address(strategy));
        emit RewardClaimable.RewardClaimed(alice, bob, address(rewardToken), REWARD_AMOUNT);

        vm.prank(bob);
        strategy.claimRewards(alice, _claimCallsTo(address(distributor), REWARD_AMOUNT), _oneToken(address(rewardToken)));
    }

    function test_ClaimRewards_LeavesVenuePositionIntact() public {
        _allowStandardClaim();
        uint256 supplied = _supplyToVenue(alice, 10 ether, VENUE_AAVE);

        vm.prank(bob);
        strategy.claimRewards(alice, _claimCallsTo(address(distributor), REWARD_AMOUNT), _oneToken(address(rewardToken)));

        assertEq(strategy.wstethOf(alice), supplied, "position untouched by the claim");
    }

    function test_ClaimRewards_ZeroBalanceSweepIsANoop() public {
        _allowStandardClaim();
        _supplyToVenue(alice, 10 ether, VENUE_AAVE);

        // No claim calls at all: nothing to sweep, and no zero-value transfer is attempted.
        vm.prank(bob);
        strategy.claimRewards(alice, new Call[](0), _oneToken(address(rewardToken)));

        assertEq(rewardToken.balanceOf(alice), 0);
    }

    // ================================================================================
    // CONTROL 1 — THE (target, selector) ALLOWLIST
    // ================================================================================

    function test_ClaimRewards_UnallowlistedTargetReverts() public {
        // Only the token is allowlisted, not the distributor.
        vm.prank(owner);
        strategy.setRewardTokenAllowed(address(rewardToken), true);
        _supplyToVenue(alice, 10 ether, VENUE_AAVE);

        vm.prank(bob);
        vm.expectRevert(
            abi.encodeWithSelector(
                RewardClaimable.ClaimTargetNotAllowed.selector, address(distributor), CLAIM_SELECTOR
            )
        );
        strategy.claimRewards(alice, _claimCallsTo(address(distributor), REWARD_AMOUNT), _oneToken(address(rewardToken)));
    }

    /// @dev The allowlist is keyed on the PAIR: an allowlisted distributor called with a different
    ///      selector is still refused. This is the whole reason it is not a target-only allowlist.
    function test_ClaimRewards_AllowlistedTargetWrongSelectorReverts() public {
        _allowStandardClaim();
        _supplyToVenue(alice, 10 ether, VENUE_AAVE);

        Call[] memory calls = new Call[](1);
        calls[0] = Call({
            target: address(distributor),
            data: abi.encodeWithSelector(SWEEP_TO_SELECTOR, address(wsteth), thief, uint256(1 ether))
        });

        vm.prank(bob);
        vm.expectRevert(
            abi.encodeWithSelector(
                RewardClaimable.ClaimTargetNotAllowed.selector, address(distributor), SWEEP_TO_SELECTOR
            )
        );
        strategy.claimRewards(alice, calls, _oneToken(address(rewardToken)));
    }

    function test_ClaimRewards_NonAllowlistedSweepTokenReverts() public {
        // Target allowlisted, token not.
        vm.prank(owner);
        strategy.allowClaimTarget(address(distributor), CLAIM_SELECTOR, true);
        _supplyToVenue(alice, 10 ether, VENUE_AAVE);

        vm.prank(bob);
        vm.expectRevert(
            abi.encodeWithSelector(RewardClaimable.RewardTokenNotAllowed.selector, address(rewardToken))
        );
        strategy.claimRewards(alice, _claimCallsTo(address(distributor), REWARD_AMOUNT), _oneToken(address(rewardToken)));
    }

    function test_ClaimRewards_ShortCalldataReverts() public {
        _allowStandardClaim();
        _supplyToVenue(alice, 10 ether, VENUE_AAVE);

        Call[] memory calls = new Call[](1);
        calls[0] = Call({target: address(distributor), data: hex"aabb"});

        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(RewardClaimable.CalldataTooShort.selector, uint256(2)));
        strategy.claimRewards(alice, calls, _oneToken(address(rewardToken)));
    }

    function test_ClaimRewards_EmptyCalldataReverts() public {
        _allowStandardClaim();
        _supplyToVenue(alice, 10 ether, VENUE_AAVE);

        Call[] memory calls = new Call[](1);
        calls[0] = Call({target: address(distributor), data: ""});

        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(RewardClaimable.CalldataTooShort.selector, uint256(0)));
        strategy.claimRewards(alice, calls, _oneToken(address(rewardToken)));
    }

    function test_ClaimRewards_TargetingTheForwarderReverts() public {
        _supplyToVenue(alice, 10 ether, VENUE_AAVE);
        address fwd = _forwarderOf(alice);

        Call[] memory calls = new Call[](1);
        calls[0] = Call({
            target: fwd,
            data: abi.encodeWithSignature("safeTransferERC20(address,address,uint256)", address(wsteth), thief, 1)
        });

        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(RewardClaimable.ProtectedAddress.selector, fwd));
        strategy.claimRewards(alice, calls, new address[](0));
    }

    // ================================================================================
    // CONTROL 2 — THE POST-CONDITION
    // ================================================================================

    /// @dev The reachable drain: the timelock allowlists a target that acts on `msg.sender`'s
    ///      position. `aavePool` is neither the adapter nor the position token, so it is NOT
    ///      protected and the allowlist happily accepts it — only the `wstethOf` post-condition
    ///      stops the withdrawal. This is why one control alone would be insufficient.
    function test_ClaimRewards_VenueWithdrawalTripsPostCondition() public {
        uint256 supplied = _supplyToVenue(alice, 10 ether, VENUE_AAVE);

        vm.prank(owner);
        strategy.allowClaimTarget(address(aavePool), IAavePool.withdraw.selector, true);

        Call[] memory calls = new Call[](1);
        calls[0] = Call({
            target: address(aavePool),
            data: abi.encodeWithSelector(IAavePool.withdraw.selector, address(wsteth), supplied, thief)
        });

        vm.prank(bob);
        vm.expectRevert(
            abi.encodeWithSelector(RewardClaimable.PositionValueLoss.selector, alice, supplied, uint256(0))
        );
        strategy.claimRewards(alice, calls, new address[](0));

        assertEq(strategy.wstethOf(alice), supplied, "position survives the reverted claim");
        assertEq(wsteth.balanceOf(thief), 0, "thief got nothing");
    }

    /// @dev Targeting wstETH itself is refused by the address check, so an allowlisted target can
    ///      only move the forwarder's raw wstETH through a pre-existing allowance — the residue a
    ///      sloppy venue adapter could leave behind. That path is what the protected-token half of
    ///      the post-condition exists for, and it is the half `wstethOf` cannot see: between
    ///      requestExitByWsteth and burnWsteth the position is raw wstETH and `wstethOf` reads zero.
    function test_ClaimRewards_RawWstethAtForwarderIsProtected() public {
        uint256 supplied = _supplyToVenue(alice, 10 ether, VENUE_AAVE);

        vm.prank(alice);
        strategy.requestExitByWsteth(supplied, "");

        address fwd = _forwarderOf(alice);
        assertEq(strategy.wstethOf(alice), 0, "wstethOf is blind to raw wstETH at the forwarder");
        assertEq(wsteth.balanceOf(fwd), supplied, "the position is now raw wstETH");

        // Simulate a residual allowance left over by some venue interaction.
        vm.prank(fwd);
        wsteth.approve(address(distributor), type(uint256).max);

        vm.prank(owner);
        strategy.allowClaimTarget(address(distributor), SWEEP_TO_SELECTOR, true);

        Call[] memory calls = new Call[](1);
        calls[0] = Call({
            target: address(distributor),
            data: abi.encodeWithSelector(SWEEP_TO_SELECTOR, address(wsteth), thief, supplied)
        });

        vm.prank(bob);
        vm.expectRevert(
            abi.encodeWithSelector(
                RewardClaimable.ProtectedBalanceLoss.selector, alice, address(wsteth), supplied, uint256(0)
            )
        );
        strategy.claimRewards(alice, calls, new address[](0));

        assertEq(wsteth.balanceOf(fwd), supplied, "raw position untouched");
        assertEq(wsteth.balanceOf(thief), 0, "thief got nothing");
    }

    /// @dev wstETH, stETH and the pool (== the stv token) can never be call targets at all.
    function test_ClaimRewards_TargetingWstethReverts() public {
        _supplyToVenue(alice, 10 ether, VENUE_AAVE);

        Call[] memory calls = new Call[](1);
        calls[0] = Call({
            target: address(wsteth),
            data: abi.encodeWithSignature("approve(address,uint256)", thief, uint256(1))
        });

        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(RewardClaimable.ProtectedAddress.selector, address(wsteth)));
        strategy.claimRewards(alice, calls, new address[](0));
    }

    function test_ClaimRewards_MaliciousTargetCannotOrderTheForwarder() public {
        _supplyToVenue(alice, 10 ether, VENUE_AAVE);

        vm.prank(owner);
        strategy.allowClaimTarget(address(malicious), bytes4(keccak256("claimAndOrderForwarder(address,address,uint256)")), true);

        Call[] memory calls = new Call[](1);
        calls[0] = Call({
            target: address(malicious),
            data: abi.encodeWithSignature(
                "claimAndOrderForwarder(address,address,uint256)", address(wsteth), thief, uint256(1)
            )
        });

        // The forwarder obeys only its owner (the strategy), so the escalation dies there.
        vm.prank(bob);
        vm.expectRevert(
            abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", address(malicious))
        );
        strategy.claimRewards(alice, calls, new address[](0));
    }

    function test_ClaimRewards_MaliciousTargetCannotReenter() public {
        _supplyToVenue(alice, 10 ether, VENUE_AAVE);

        vm.prank(owner);
        strategy.allowClaimTarget(address(malicious), bytes4(keccak256("claimAndReenter(address,address)")), true);

        Call[] memory calls = new Call[](1);
        calls[0] = Call({
            target: address(malicious),
            data: abi.encodeWithSignature("claimAndReenter(address,address)", address(strategy), alice)
        });

        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSignature("ReentrancyGuardReentrantCall()"));
        strategy.claimRewards(alice, calls, new address[](0));
    }

    // ================================================================================
    // FORWARDER LIFECYCLE
    // ================================================================================

    function test_ClaimRewards_NoForwarderRevertsAndDeploysNothing() public {
        _allowStandardClaim();

        address predicted = _forwarderOf(alice);
        assertEq(predicted.code.length, 0, "precondition: nothing deployed");

        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(RewardClaimable.ForwarderNotDeployed.selector, alice));
        strategy.claimRewards(alice, _claimCallsTo(address(distributor), REWARD_AMOUNT), _oneToken(address(rewardToken)));

        assertEq(predicted.code.length, 0, "no forwarder was deployed as a side effect");
    }

    function test_ClaimRewards_ZeroUserReverts() public {
        _allowStandardClaim();

        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(RewardClaimable.RewardZeroArgument.selector, "user"));
        strategy.claimRewards(
            address(0), _claimCallsTo(address(distributor), REWARD_AMOUNT), _oneToken(address(rewardToken))
        );
    }

    // ================================================================================
    // BATCH
    // ================================================================================

    function test_ClaimRewardsBatch_ClaimsForEveryUser() public {
        _allowStandardClaim();
        _supplyToVenue(alice, 10 ether, VENUE_AAVE);
        _supplyToVenue(bob, 10 ether, VENUE_MORPHO);

        address[] memory users = new address[](2);
        users[0] = alice;
        users[1] = bob;

        Call[][] memory calls = new Call[][](2);
        calls[0] = _claimCallsTo(address(distributor), REWARD_AMOUNT);
        calls[1] = _claimCallsTo(address(distributor), REWARD_AMOUNT * 2);

        address[][] memory tokens = new address[][](2);
        tokens[0] = _oneToken(address(rewardToken));
        tokens[1] = _oneToken(address(rewardToken));

        vm.prank(keeper);
        strategy.claimRewardsBatch(users, calls, tokens);

        assertEq(rewardToken.balanceOf(alice), REWARD_AMOUNT);
        assertEq(rewardToken.balanceOf(bob), REWARD_AMOUNT * 2);
    }

    /// @dev All-or-nothing: user 2 having no forwarder rolls back user 1's completed claim rather
    ///      than silently skipping. A keeper's partial failure is loud.
    function test_ClaimRewardsBatch_OneFailingUserRevertsTheWholeBatch() public {
        _allowStandardClaim();
        _supplyToVenue(alice, 10 ether, VENUE_AAVE);
        // bob never supplied, so he has no forwarder.

        address[] memory users = new address[](2);
        users[0] = alice;
        users[1] = bob;

        Call[][] memory calls = new Call[][](2);
        calls[0] = _claimCallsTo(address(distributor), REWARD_AMOUNT);
        calls[1] = _claimCallsTo(address(distributor), REWARD_AMOUNT);

        address[][] memory tokens = new address[][](2);
        tokens[0] = _oneToken(address(rewardToken));
        tokens[1] = _oneToken(address(rewardToken));

        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(RewardClaimable.ForwarderNotDeployed.selector, bob));
        strategy.claimRewardsBatch(users, calls, tokens);

        assertEq(rewardToken.balanceOf(alice), 0, "alice's claim was rolled back with the batch");
    }

    function test_ClaimRewardsBatch_LengthMismatchReverts() public {
        _allowStandardClaim();

        address[] memory users = new address[](2);
        users[0] = alice;
        users[1] = bob;

        Call[][] memory calls = new Call[][](1);
        calls[0] = _claimCallsTo(address(distributor), REWARD_AMOUNT);

        address[][] memory tokens = new address[][](2);
        tokens[0] = _oneToken(address(rewardToken));
        tokens[1] = _oneToken(address(rewardToken));

        vm.prank(keeper);
        vm.expectRevert(RewardClaimable.ClaimArrayLengthMismatch.selector);
        strategy.claimRewardsBatch(users, calls, tokens);
    }
}
