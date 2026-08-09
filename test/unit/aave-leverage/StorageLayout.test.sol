// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {AaveLeverageStrategy} from "src/strategy/AaveLeverageStrategy.sol";

import {SetupAaveLeverageStrategy} from "./SetupAaveLeverageStrategy.sol";

/**
 * @title AaveLeverageStrategyStorageLayoutTest
 * @notice Pins AaveLeverageStrategy's storage to the ERC-7201 namespace its own comment documents.
 * @dev The slot constant is hardcoded in the contract with the derivation written above it as a
 *      comment. Those two drifted apart once already: the constant held a hand-written value
 *      (0x4f2a1c6d…0e00) that was not the keccak derivation at all. Nothing broke — any unique slot
 *      "works" — but it silently forfeited the ERC-7201 collision-avoidance guarantee, and anyone
 *      regenerating the constant from the comment would have moved the whole struct. These tests
 *      make that class of drift fail loudly instead.
 *
 *      The layout asserted here is:
 *        base + 0  -> mapping(bytes32 requestId => ExitRequest)   [user, wsteth, finalized]
 *        base + 1  -> mapping(address user => uint256 nonce)
 *        base + 2  -> bool reentrancyLocked
 */
contract AaveLeverageStrategyStorageLayoutTest is SetupAaveLeverageStrategy {
    /// @dev Recomputed here from the namespace string rather than copied from the contract, so a
    /// changed constant cannot make these tests pass by moving the goalposts with it.
    function _expectedBaseSlot() internal pure returns (bytes32) {
        return keccak256(abi.encode(uint256(keccak256("pool.storage.AaveLeverageStrategy")) - 1))
            & ~bytes32(uint256(0xff));
    }

    function _exitRequestSlot(bytes32 requestId) internal pure returns (bytes32) {
        return keccak256(abi.encode(requestId, _expectedBaseSlot()));
    }

    function _exitNonceSlot(address user) internal pure returns (bytes32) {
        return keccak256(abi.encode(user, bytes32(uint256(_expectedBaseSlot()) + 1)));
    }

    function _reentrancyLockSlot() internal pure returns (bytes32) {
        return bytes32(uint256(_expectedBaseSlot()) + 2);
    }

    function _load(bytes32 slot) internal view returns (uint256) {
        return uint256(vm.load(address(strategy), slot));
    }

    // =================================================================================
    // NAMESPACE SHAPE
    // =================================================================================

    /// @dev ERC-7201 masks off the low byte so the namespace root can never collide with a
    /// standard sequential slot and leaves 255 slots of headroom below it.
    function test_BaseSlot_IsErc7201Shaped() public pure {
        assertEq(uint256(_expectedBaseSlot()) & 0xff, 0, "low byte must be zeroed");
    }

    /// @dev AaveLeverageStrategy inherits both FeaturePausable and StrategyCallForwarderRegistry,
    /// so all three namespaces share one contract's storage. Collision here would be silent
    /// corruption, which is the entire reason the ERC-7201 derivation exists.
    function test_BaseSlot_DoesNotCollideWithInheritedNamespaces() public pure {
        bytes32 featurePausable = keccak256(abi.encode(uint256(keccak256("pool.storage.FeaturePausable")) - 1))
            & ~bytes32(uint256(0xff));
        bytes32 forwarderRegistry = keccak256(
            abi.encode(uint256(keccak256("pool.storage.StrategyCallForwarderRegistry")) - 1)
        ) & ~bytes32(uint256(0xff));

        assertTrue(_expectedBaseSlot() != featurePausable);
        assertTrue(_expectedBaseSlot() != forwarderRegistry);
        assertTrue(featurePausable != forwarderRegistry);
    }

    // =================================================================================
    // EXIT REQUESTS LIVE AT base + 0
    // =================================================================================

    function test_ExitRequest_IsWrittenAtTheDerivedSlot() public {
        uint256 collateral = _openBasePosition(alice, 4 ether);

        bytes32 entry = _exitRequestSlot(keccak256(abi.encode(alice, collateral, uint256(0), block.timestamp)));
        assertEq(_load(entry), 0, "nothing should live there before the request");

        vm.prank(alice);
        bytes32 requestId = strategy.requestExitByWsteth(collateral, "");

        // ExitRequest packs as: word 0 = user (address), word 1 = wsteth, word 2 = finalized.
        assertEq(_exitRequestSlot(requestId), entry, "request id derivation drifted");
        assertEq(_load(entry), uint256(uint160(alice)), "ExitRequest.user not at the derived slot");
        assertEq(_load(bytes32(uint256(entry) + 1)), collateral, "ExitRequest.wsteth not at derived slot + 1");
        assertEq(_load(bytes32(uint256(entry) + 2)), 0, "ExitRequest.finalized should still be false");
    }

    function test_ExitRequest_FinalizedFlagFlipsAtTheDerivedSlot() public {
        uint256 collateral = _openBasePosition(alice, 4 ether);

        vm.prank(alice);
        bytes32 requestId = strategy.requestExitByWsteth(collateral, "");

        bytes32 finalizedSlot = bytes32(uint256(_exitRequestSlot(requestId)) + 2);
        assertEq(_load(finalizedSlot), 0);

        vm.prank(alice);
        strategy.finalizeRequestExit(requestId);

        assertEq(_load(finalizedSlot), 1, "ExitRequest.finalized not at derived slot + 2");
    }

    // =================================================================================
    // EXIT NONCE LIVES AT base + 1
    // =================================================================================

    function test_ExitNonce_IsWrittenAtTheDerivedSlot() public {
        uint256 collateral = _openBasePosition(alice, 4 ether);

        assertEq(_load(_exitNonceSlot(alice)), 0, "nonce starts at zero");

        vm.startPrank(alice);
        strategy.requestExitByWsteth(collateral / 4, "");
        assertEq(_load(_exitNonceSlot(alice)), 1, "nonce not at the derived slot");

        strategy.requestExitByWsteth(collateral / 4, "");
        assertEq(_load(_exitNonceSlot(alice)), 2, "nonce should increment per request");
        vm.stopPrank();
    }

    /// @dev The nonce mapping is keyed per user, so bob's slot must be untouched by alice.
    function test_ExitNonce_IsPerUser() public {
        uint256 collateral = _openBasePosition(alice, 4 ether);

        vm.prank(alice);
        strategy.requestExitByWsteth(collateral, "");

        assertEq(_load(_exitNonceSlot(alice)), 1);
        assertEq(_load(_exitNonceSlot(bob)), 0, "bob's nonce must be independent");
    }

    // =================================================================================
    // REENTRANCY LOCK LIVES AT base + 2
    // =================================================================================

    /// @dev The lock is set and cleared within a single call, so from outside it must always read
    /// false — but it has to be at the derived slot for the guard to be reading its own flag
    /// rather than aliasing a neighbouring namespace.
    function test_ReentrancyLock_IsClearAtRestAtTheDerivedSlot() public {
        assertEq(_load(_reentrancyLockSlot()), 0);

        uint256 collateral = _openBasePosition(alice, 4 ether);
        assertEq(_load(_reentrancyLockSlot()), 0, "lock must be released after supply");

        vm.prank(alice);
        strategy.requestExitByWsteth(collateral, "");
        assertEq(_load(_reentrancyLockSlot()), 0, "lock must be released after exit");
    }

    /// @dev Forcing the flag on at the derived slot must make the guard fire. If the constant ever
    /// drifts from the derivation again, the guard would be reading a different slot and this call
    /// would succeed instead of reverting.
    function test_ReentrancyLock_GuardReadsTheDerivedSlot() public {
        vm.store(address(strategy), _reentrancyLockSlot(), bytes32(uint256(1)));

        vm.prank(alice);
        vm.expectRevert(AaveLeverageStrategy.Reentrant.selector);
        strategy.supply{value: 1 ether}(address(0), 0, "");

        vm.prank(alice);
        vm.expectRevert(AaveLeverageStrategy.Reentrant.selector);
        strategy.requestExitByWsteth(1, "");
    }

    // =================================================================================
    // NO OVERLAP WITH THE NEIGHBOURING NAMESPACES IN PRACTICE
    // =================================================================================

    /// @dev End-to-end check that the three namespaces coexist: exercise all of them, then confirm
    /// each still reads back what it wrote.
    function test_AllThreeNamespacesCoexistInOneContract() public {
        uint256 collateral = _openBasePosition(alice, 4 ether);

        // StrategyCallForwarderRegistry namespace — forwarder cached for alice.
        address fwd = _forwarderOf(alice);
        assertGt(fwd.code.length, 0);

        // FeaturePausable namespace — pause then resume supply.
        vm.startPrank(owner);
        strategy.pauseSupply();
        assertTrue(strategy.isFeaturePaused(strategy.SUPPLY_FEATURE()));
        strategy.resumeSupply();
        vm.stopPrank();
        assertFalse(strategy.isFeaturePaused(strategy.SUPPLY_FEATURE()));

        // AaveLeverageStrategy namespace — exit request bookkeeping.
        vm.prank(alice);
        bytes32 requestId = strategy.requestExitByWsteth(collateral, "");

        assertEq(_load(_exitRequestSlot(requestId)), uint256(uint160(alice)));
        assertEq(_load(_exitNonceSlot(alice)), 1);
        assertEq(_forwarderOf(alice), fwd, "forwarder registry entry must survive");
    }
}
