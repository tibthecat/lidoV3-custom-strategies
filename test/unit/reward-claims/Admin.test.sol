// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {LendingRouterStrategy} from "src/strategy/LendingRouterStrategy.sol";
import {RewardClaimable} from "src/strategy/RewardClaimable.sol";
import {AaveVenueAdapter} from "src/strategy/adapters/AaveVenueAdapter.sol";

import {SetupRewardClaims} from "./SetupRewardClaims.sol";

contract RewardClaimsAdminTest is SetupRewardClaims {
    // ================================================================================
    // THE SHIPPED DEFAULT
    // ================================================================================

    function test_AllowlistsShipEmpty() public view {
        assertFalse(strategy.isClaimTargetAllowed(address(distributor), CLAIM_SELECTOR));
        assertFalse(strategy.isClaimTargetAllowedForAny(address(distributor)));
        assertFalse(strategy.isRewardTokenAllowed(address(rewardToken)));
    }

    function test_RewardManagerRoleIsNotGrantedByInitialize() public {
        LendingRouterStrategy fresh = _deployStrategyRaw(false);
        bytes32 rewardManagerRole = fresh.REWARD_MANAGER_ROLE();
        assertEq(fresh.getRoleMemberCount(rewardManagerRole), 0, "reward manager role is never granted on init");
    }

    // ================================================================================
    // allowClaimTarget
    // ================================================================================

    function test_AllowClaimTarget_SetsAndClears() public {
        vm.prank(owner);
        strategy.allowClaimTarget(address(distributor), CLAIM_SELECTOR, true);
        assertTrue(strategy.isClaimTargetAllowed(address(distributor), CLAIM_SELECTOR));
        assertTrue(strategy.isClaimTargetAllowedForAny(address(distributor)));

        vm.prank(owner);
        strategy.allowClaimTarget(address(distributor), CLAIM_SELECTOR, false);
        assertFalse(strategy.isClaimTargetAllowed(address(distributor), CLAIM_SELECTOR));
        assertFalse(strategy.isClaimTargetAllowedForAny(address(distributor)));
    }

    /// @dev Setting the same value twice must not double-count, or the "allowlisted for anything"
    ///      view would never clear.
    function test_AllowClaimTarget_IdempotentSetDoesNotSkewTheCount() public {
        vm.startPrank(owner);
        strategy.allowClaimTarget(address(distributor), CLAIM_SELECTOR, true);
        strategy.allowClaimTarget(address(distributor), CLAIM_SELECTOR, true);
        strategy.allowClaimTarget(address(distributor), CLAIM_SELECTOR, false);
        vm.stopPrank();

        assertFalse(strategy.isClaimTargetAllowedForAny(address(distributor)));
    }

    function test_AllowClaimTarget_TracksSelectorsIndependently() public {
        vm.startPrank(owner);
        strategy.allowClaimTarget(address(distributor), CLAIM_SELECTOR, true);
        strategy.allowClaimTarget(address(distributor), SWEEP_TO_SELECTOR, true);
        strategy.allowClaimTarget(address(distributor), CLAIM_SELECTOR, false);
        vm.stopPrank();

        assertFalse(strategy.isClaimTargetAllowed(address(distributor), CLAIM_SELECTOR));
        assertTrue(strategy.isClaimTargetAllowed(address(distributor), SWEEP_TO_SELECTOR));
        assertTrue(strategy.isClaimTargetAllowedForAny(address(distributor)));
    }

    function test_AllowClaimTarget_EoaTargetReverts() public {
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(RewardClaimable.TargetHasNoCode.selector, thief));
        strategy.allowClaimTarget(thief, CLAIM_SELECTOR, true);
    }

    function test_AllowClaimTarget_ZeroTargetReverts() public {
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(RewardClaimable.RewardZeroArgument.selector, "target"));
        strategy.allowClaimTarget(address(0), CLAIM_SELECTOR, true);
    }

    /// @dev Removal never checks anything, so an entry is always reversible.
    function test_AllowClaimTarget_RemovalOfProtectedAddressIsPermitted() public {
        vm.prank(owner);
        strategy.allowClaimTarget(POOL_ADDR(), CLAIM_SELECTOR, false);
        assertFalse(strategy.isClaimTargetAllowed(POOL_ADDR(), CLAIM_SELECTOR));
    }

    // ================================================================================
    // PROTECTED ADDRESSES
    // ================================================================================

    function test_AllowClaimTarget_RejectsPoolAndStv() public {
        // The pool contract IS the stv token — one address, both roles.
        _expectProtectedTarget(address(pool));
    }

    function test_AllowClaimTarget_RejectsWsteth() public {
        _expectProtectedTarget(address(wsteth));
    }

    function test_AllowClaimTarget_RejectsSteth() public {
        _expectProtectedTarget(address(steth));
    }

    function test_AllowClaimTarget_RejectsWithdrawalQueue() public {
        _expectProtectedTarget(address(withdrawalQueue));
    }

    function test_AllowClaimTarget_RejectsTheStrategyItself() public {
        _expectProtectedTarget(address(strategy));
    }

    function test_AllowClaimTarget_RejectsVenuePositionToken() public {
        _expectProtectedTarget(address(aToken));
    }

    function test_AllowClaimTarget_RejectsVenueAdapter() public {
        _expectProtectedTarget(address(aaveAdapter));
        _expectProtectedTarget(address(morphoAdapter));
    }

    function test_SetRewardTokenAllowed_RejectsProtectedTokens() public {
        _expectProtectedToken(address(pool));
        _expectProtectedToken(address(wsteth));
        _expectProtectedToken(address(steth));
        _expectProtectedToken(address(aToken));
    }

    function test_SetRewardTokenAllowed_SetsAndClears() public {
        vm.prank(owner);
        strategy.setRewardTokenAllowed(address(rewardToken), true);
        assertTrue(strategy.isRewardTokenAllowed(address(rewardToken)));

        vm.prank(owner);
        strategy.setRewardTokenAllowed(address(rewardToken), false);
        assertFalse(strategy.isRewardTokenAllowed(address(rewardToken)));
    }

    function test_SetRewardTokenAllowed_ZeroTokenReverts() public {
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(RewardClaimable.RewardZeroArgument.selector, "token"));
        strategy.setRewardTokenAllowed(address(0), true);
    }

    // ================================================================================
    // THE TWO LISTS CANNOT CROSS, IN EITHER ORDER
    // ================================================================================

    /// @dev A venue registered AFTER its position token was allowlisted would otherwise leave a
    ///      stale entry. Claiming re-checks protection at call time, so it could never be exploited
    ///      — but registration fails loudly rather than leaving the timelock guessing.
    function test_AddVenue_RejectsAdapterWhosePositionTokenIsClaimAllowlisted() public {
        AaveVenueAdapter extra = new AaveVenueAdapter(address(wsteth), address(aavePool), address(distributor));

        vm.prank(owner);
        strategy.allowClaimTarget(address(distributor), CLAIM_SELECTOR, true);

        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(LendingRouterStrategy.AddressIsClaimAllowlisted.selector, address(distributor))
        );
        strategy.addVenue(7, address(extra));
    }

    function test_AddVenue_RejectsAdapterWhosePositionTokenIsARewardToken() public {
        AaveVenueAdapter extra = new AaveVenueAdapter(address(wsteth), address(aavePool), address(rewardToken));

        vm.prank(owner);
        strategy.setRewardTokenAllowed(address(rewardToken), true);

        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(LendingRouterStrategy.AddressIsClaimAllowlisted.selector, address(rewardToken))
        );
        strategy.addVenue(7, address(extra));
    }

    function test_AddVenue_ProtectsTheNewAdapterAndPositionToken() public {
        AaveVenueAdapter extra = new AaveVenueAdapter(address(wsteth), address(aavePool), address(aToken));
        vm.prank(owner);
        strategy.addVenue(7, address(extra));

        _expectProtectedTarget(address(extra));
    }

    // ================================================================================
    // ROLES
    // ================================================================================

    function test_AllowClaimTarget_RequiresRewardManagerRole() public {
        // Hoisted: reading the role inline would consume the prank.
        bytes32 rewardManagerRole = strategy.REWARD_MANAGER_ROLE();
        bytes4 selector = CLAIM_SELECTOR;
        address target = address(distributor);

        vm.prank(bob);
        vm.expectRevert(
            abi.encodeWithSignature("AccessControlUnauthorizedAccount(address,bytes32)", bob, rewardManagerRole)
        );
        strategy.allowClaimTarget(target, selector, true);
    }

    function test_SetRewardTokenAllowed_RequiresRewardManagerRole() public {
        bytes32 rewardManagerRole = strategy.REWARD_MANAGER_ROLE();
        address token = address(rewardToken);

        vm.prank(bob);
        vm.expectRevert(
            abi.encodeWithSignature("AccessControlUnauthorizedAccount(address,bytes32)", bob, rewardManagerRole)
        );
        strategy.setRewardTokenAllowed(token, true);
    }

    /// @dev DEFAULT_ADMIN_ROLE alone is not enough — the timelock must grant itself the role first,
    ///      which is the step the deploy runbook spells out.
    function test_DefaultAdminWithoutRewardManagerRoleIsRefused() public {
        LendingRouterStrategy fresh = _deployStrategyRaw(false);
        bytes32 rewardManagerRole = fresh.REWARD_MANAGER_ROLE();
        address target = address(distributor);
        bytes4 selector = CLAIM_SELECTOR;

        vm.prank(owner); // owner holds DEFAULT_ADMIN_ROLE on `fresh`, but not REWARD_MANAGER_ROLE
        vm.expectRevert(
            abi.encodeWithSignature("AccessControlUnauthorizedAccount(address,bytes32)", owner, rewardManagerRole)
        );
        fresh.allowClaimTarget(target, selector, true);
    }

    // ================================================================================
    // HELPERS
    // ================================================================================

    function POOL_ADDR() internal view returns (address) {
        return address(pool);
    }

    function _expectProtectedTarget(address account) internal {
        bytes4 selector = CLAIM_SELECTOR;
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(RewardClaimable.ProtectedAddress.selector, account));
        strategy.allowClaimTarget(account, selector, true);
    }

    function _expectProtectedToken(address account) internal {
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(RewardClaimable.ProtectedAddress.selector, account));
        strategy.setRewardTokenAllowed(account, true);
    }
}
