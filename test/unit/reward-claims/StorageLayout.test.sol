// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {SetupRewardClaims} from "./SetupRewardClaims.sol";

/**
 * @title RewardClaimsStorageLayoutTest
 * @notice Proves RewardClaimable's ERC-7201 namespace is derived correctly and cannot collide with
 *         the namespaces already in use by LendingRouterStrategy and its other mixins.
 * @dev This is the highest-risk detail in the mixin: it is inherited into strategies deployed
 *      behind OssifiableProxy, where a mis-derived or duplicated slot silently corrupts the venue
 *      registry instead of failing loudly.
 */
contract RewardClaimsStorageLayoutTest is SetupRewardClaims {
    /// @dev The four namespaces live in the same inheritance chain.
    bytes32 internal constant REWARD_CLAIMABLE_SLOT =
        0xe172ddcfe9cb0a33b36b00e4365f5fe42c6ab3a473250bff71ff98cbb0551d00;
    bytes32 internal constant LENDING_ROUTER_SLOT =
        0x9437fb97776267d2f9ba98129f83f155e7f7c29e18c7282b4ea68bd0a9f69e00;
    bytes32 internal constant CALL_FORWARDER_SLOT =
        0x3074294e9a887c21033ca796133e603629c1fad03ac5b84cce0cfe20ad599d00;
    bytes32 internal constant FEATURE_PAUSABLE_SLOT =
        0x15990678dc6e70d79055b1ed64b76145ce68c29f966eaa9eea39165e8a41bd00;

    function test_NamespaceMatchesErc7201Derivation() public pure {
        bytes32 derived =
            keccak256(abi.encode(uint256(keccak256("pool.storage.RewardClaimable")) - 1)) & ~bytes32(uint256(0xff));
        assertEq(derived, REWARD_CLAIMABLE_SLOT, "namespace constant does not match its documented derivation");
    }

    function test_NamespaceIsDistinctFromEveryOtherInTheChain() public pure {
        assertTrue(REWARD_CLAIMABLE_SLOT != LENDING_ROUTER_SLOT);
        assertTrue(REWARD_CLAIMABLE_SLOT != CALL_FORWARDER_SLOT);
        assertTrue(REWARD_CLAIMABLE_SLOT != FEATURE_PAUSABLE_SLOT);
    }

    /// @dev The struct occupies a small run of slots from its base. Nothing else may sit there.
    function test_NamespacesAreFarApart() public pure {
        bytes32[4] memory slots =
            [REWARD_CLAIMABLE_SLOT, LENDING_ROUTER_SLOT, CALL_FORWARDER_SLOT, FEATURE_PAUSABLE_SLOT];
        for (uint256 i = 0; i < slots.length; ++i) {
            for (uint256 j = i + 1; j < slots.length; ++j) {
                uint256 a = uint256(slots[i]);
                uint256 b = uint256(slots[j]);
                uint256 gap = a > b ? a - b : b - a;
                assertGt(gap, 1024, "namespaces are close enough for struct fields to overlap");
            }
        }
    }

    // ================================================================================
    // BEHAVIOURAL: WRITING ONE NAMESPACE DOES NOT DISTURB THE OTHER
    // ================================================================================

    function test_WritingRewardAllowlistLeavesRouterStateIntact() public {
        _supplyToVenue(alice, 10 ether, VENUE_AAVE);

        uint16 defaultVenueBefore = strategy.defaultVenueId();
        address adapterBefore = strategy.adapterOf(VENUE_AAVE);
        uint256 activeVenuesBefore = strategy.activeVenuesOf(alice);
        uint256 wstethBefore = strategy.wstethOf(alice);
        bytes32 routerBaseBefore = vm.load(address(strategy), LENDING_ROUTER_SLOT);

        vm.startPrank(owner);
        strategy.allowClaimTarget(address(distributor), CLAIM_SELECTOR, true);
        strategy.setRewardTokenAllowed(address(rewardToken), true);
        vm.stopPrank();

        assertEq(strategy.defaultVenueId(), defaultVenueBefore);
        assertEq(strategy.adapterOf(VENUE_AAVE), adapterBefore);
        assertEq(strategy.activeVenuesOf(alice), activeVenuesBefore);
        assertEq(strategy.wstethOf(alice), wstethBefore);
        assertEq(vm.load(address(strategy), LENDING_ROUTER_SLOT), routerBaseBefore);
    }

    function test_WritingRouterStateLeavesRewardAllowlistIntact() public {
        vm.startPrank(owner);
        strategy.allowClaimTarget(address(distributor), CLAIM_SELECTOR, true);
        strategy.setRewardTokenAllowed(address(rewardToken), true);
        vm.stopPrank();

        bytes32 rewardBaseBefore = vm.load(address(strategy), REWARD_CLAIMABLE_SLOT);

        vm.startPrank(owner);
        strategy.setDefaultVenueId(VENUE_MORPHO);
        strategy.setMinRebalanceInterval(1 days);
        strategy.setRebalanceToleranceBps(25);
        vm.stopPrank();
        _supplyToVenue(alice, 10 ether, VENUE_AAVE);

        assertTrue(strategy.isClaimTargetAllowed(address(distributor), CLAIM_SELECTOR));
        assertTrue(strategy.isClaimTargetAllowedForAny(address(distributor)));
        assertTrue(strategy.isRewardTokenAllowed(address(rewardToken)));
        assertEq(vm.load(address(strategy), REWARD_CLAIMABLE_SLOT), rewardBaseBefore);
    }
}
