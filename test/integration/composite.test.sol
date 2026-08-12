// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {StvStrategyPoolHarness} from "test/utils/StvStrategyPoolHarness.sol";

import {StvStETHPool} from "../../src/StvStETHPool.sol";
import {AaveStrategyFactory} from "../../src/factories/AaveStrategyFactory.sol";
import {CompositeStrategyFactory} from "../../src/factories/CompositeStrategyFactory.sol";
import {LendingRouterStrategyFactory} from "../../src/factories/LendingRouterStrategyFactory.sol";
import {IStrategy} from "../../src/interfaces/IStrategy.sol";
import {CompositeStrategy} from "../../src/strategy/CompositeStrategy.sol";
import {AaveVenueAdapter} from "../../src/strategy/adapters/AaveVenueAdapter.sol";

/**
 * @title CompositeIntegrationTest
 * @notice Mainnet-fork integration test for CompositeStrategy (Milestone 1), mirroring
 *         LendingRouterIntegrationTest's shape (real Lido core via _initializeCore(),
 *         StvStrategyPoolHarness). Composes two live, synchronous children against the **real Aave v3
 *         wstETH reserve**:
 *           - child 0: AaveStrategy
 *           - child 1: LendingRouterStrategy with a single real-Aave venue
 *         at 50/50 weight.
 * @dev Both children are deployed with their own allowlist DISABLED (constraint 7): only the composite
 *      proxy is allowlisted on the pool by Factory.createPoolFinish, and the composite performs the
 *      depositETH leg itself, so supply works with un-allowlisted children — asserted directly below.
 *
 *      Ship-paused resume is idempotent: the composite and the LendingRouter child re-pause in
 *      initialize(); the AaveStrategy child does NOT (its constructor pause never reaches the proxy),
 *      so it ships unpaused. _resumeIfPaused handles both.
 *
 *      Run: just test-integration composite.test.sol   (needs a mainnet fork).
 */
contract CompositeIntegrationTest is StvStrategyPoolHarness {
    address public constant AAVE_POOL = 0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2;
    address public constant A_WSTETH = 0x0B925eD163218f6662a35e0f0371Ac234f9E9371;

    CompositeStrategy public composite;
    StvStETHPool public pool;

    address public child0; // AaveStrategy
    address public child1; // LendingRouterStrategy

    WrapperContext public ctx;

    function isValidBlock() internal view returns (bool) {
        return block.chainid == 1 && block.number >= 24684689;
    }

    /// @dev Wires COMPOSITE: an AaveStrategy child (real Aave) and a LendingRouterStrategy child (real
    ///      Aave venue), 50/50. Kept out of the base harness so its locals never enter the shared
    ///      _deployWrapperSystem frame (which would hit stack-too-deep under via_ir).
    function _selectStrategyFactory(StrategyKind strategyKind, bytes memory deployParams)
        internal
        override
        returns (address strategyFactoryAddress, bytes memory strategyDeployBytes)
    {
        if (strategyKind != StrategyKind.COMPOSITE) {
            return super._selectStrategyFactory(strategyKind, deployParams);
        }

        address[] memory childFactories = new address[](2);
        childFactories[0] = address(new AaveStrategyFactory(AAVE_POOL, A_WSTETH));
        childFactories[1] = address(new LendingRouterStrategyFactory());

        uint16[] memory weights = new uint16[](2);
        weights[0] = 5_000;
        weights[1] = 5_000;

        // Child 1's single Aave venue adapter.
        address[] memory adapters = new address[](1);
        adapters[0] = address(new AaveVenueAdapter(address(wsteth), AAVE_POOL, A_WSTETH));

        bytes[] memory childDeployBytes = new bytes[](2);
        childDeployBytes[0] = abi.encode(false); // AaveStrategy: allowlist disabled
        childDeployBytes[1] = abi.encode(false, adapters, uint16(0)); // LendingRouter: allowlist off, venue 0 default

        strategyDeployBytes = abi.encode(false, childFactories, weights, childDeployBytes);
        strategyFactoryAddress = address(new CompositeStrategyFactory());
    }

    function _grantRoleViaTimelock(address target, bytes32 role, address account) internal {
        bytes memory data = abi.encodeWithSignature("grantRole(bytes32,address)", role, account);
        vm.startPrank(NODE_OPERATOR);
        ctx.timelock.schedule(target, 0, data, bytes32(0), bytes32(0), 0);
        ctx.timelock.execute(target, 0, data, bytes32(0), bytes32(0));
        vm.stopPrank();
    }

    /// @dev Grants SUPPLY_RESUME_ROLE to NODE_OPERATOR via the timelock and resumes — but only if the
    ///      target is actually paused (AaveStrategy ships unpaused; resuming it would revert).
    function _resumeIfPaused(address target) internal {
        if (!IChildLike(target).isFeaturePaused(IChildLike(target).SUPPLY_FEATURE())) return;
        _grantRoleViaTimelock(target, IChildLike(target).SUPPLY_RESUME_ROLE(), NODE_OPERATOR);
        vm.prank(NODE_OPERATOR);
        IChildLike(target).resumeSupply();
    }

    function setUp() public {
        if (!isValidBlock()) vm.skip(true);
        _initializeCore();

        ctx = _deployStvStETHPool(true, 0, 0, StrategyKind.COMPOSITE, "");
        pool = StvStETHPool(payable(ctx.pool));
        strategy = IStrategy(ctx.strategy);
        composite = CompositeStrategy(payable(ctx.strategy));

        (child0,,) = composite.childAt(0);
        (child1,,) = composite.childAt(1);

        // Bring the composite and every (paused) child live — the multi-step unpause a deploy runbook
        // performs.
        _resumeIfPaused(address(composite));
        _resumeIfPaused(child0);
        _resumeIfPaused(child1);
    }

    function _fwdC(address user) internal view returns (address) {
        return address(composite.getStrategyCallForwarderAddress(user));
    }

    /// @dev Total mintable if `user` supplies `eth` split by current enabled weights, minus a small
    ///      buffer so per-child rounding never trips InsufficientMintingCapacity on the last slice.
    function _compositeMintable(address user, uint256 eth) internal view returns (uint256 sum) {
        uint256 n = composite.childCount();
        for (uint256 i = 0; i < n; ++i) {
            (, uint16 weightBps, bool enabled) = composite.childAt(i);
            if (!enabled) continue;
            uint256 ethSlice = (eth * weightBps) / 10_000;
            sum += pool.remainingMintingCapacitySharesOf(composite.childForwarderOf(i, user), ethSlice);
        }
        if (sum > 100) sum -= 100;
    }

    function _emptyPerChild(uint256 enabled) internal pure returns (bytes[] memory perChild) {
        perChild = new bytes[](enabled);
        for (uint256 i = 0; i < enabled; ++i) {
            perChild[i] = bytes("");
        }
    }

    function _supply(address user, uint256 eth) internal returns (uint256 minted) {
        core.increaseBufferedEther(steth.totalSupply() * 1 / 100);
        minted = _compositeMintable(user, eth);
        vm.prank(user);
        composite.supply{value: eth}(address(0), minted, abi.encode(_emptyPerChild(2)));
    }

    // ================================================================================
    // TESTS
    // ================================================================================

    function testConstraint7ChildrenNotAllowlistedButSupplyWorks() public {
        if (!isValidBlock()) vm.skip(true);

        // Only the composite is allowlisted; the children are not.
        assertTrue(pool.isAllowListed(address(composite)), "composite allowlisted");
        assertFalse(pool.isAllowListed(child0), "child0 not allowlisted");
        assertFalse(pool.isAllowListed(child1), "child1 not allowlisted");

        // Supply still works, because the composite (the allowlisted caller) performs depositETH.
        uint256 minted = _supply(USER1, 4 ether);
        assertGt(minted, 0, "minted");
        assertApproxEqAbs(composite.wstethOf(USER1), minted, 4, "composite value ~ minted");
    }

    function testSupplySplitsAcrossChildren() public {
        if (!isValidBlock()) vm.skip(true);

        uint256 minted = _supply(USER1, 4 ether);
        address fwdC = _fwdC(USER1);

        uint256 bal0 = IChildLike(child0).wstethOf(fwdC);
        uint256 bal1 = IChildLike(child1).wstethOf(fwdC);

        // 50/50 split (allow a couple wei of Aave ray-math rounding per child).
        assertApproxEqAbs(bal0, minted / 2, 3, "child0 ~half");
        assertApproxEqAbs(bal1, minted / 2, 3, "child1 ~half");
        assertApproxEqAbs(bal0 + bal1, minted, 4, "sum ~ minted");
    }

    function testCompositeExitRoundTrip() public {
        if (!isValidBlock()) vm.skip(true);

        _supply(USER1, 4 ether);
        uint256 total = composite.wstethOf(USER1);
        assertGt(total, 0, "position");

        vm.prank(USER1);
        bytes32 reqId = composite.requestExitByWsteth(total, "");

        (, uint256 subTotal) = composite.settlementStatusOf(reqId);
        assertEq(subTotal, 2, "both children exited");

        vm.prank(USER1);
        composite.finalizeRequestExit(reqId);
        (uint256 settled, uint256 total2) = composite.settlementStatusOf(reqId);
        assertEq(settled, total2, "all settled");

        // Raw wstETH is back at each child forwarder; venue positions drained.
        uint256 raw0 = IERC20Like(address(wsteth)).balanceOf(composite.childForwarderOf(0, USER1));
        uint256 raw1 = IERC20Like(address(wsteth)).balanceOf(composite.childForwarderOf(1, USER1));
        assertApproxEqAbs(raw0 + raw1, total, 4, "raw wstETH back across children");
        assertApproxEqAbs(composite.wstethOf(USER1), 0, 4, "venue positions drained");
    }

    function testRevertSupplyWhilePaused() public {
        if (!isValidBlock()) vm.skip(true);

        vm.prank(NODE_OPERATOR);
        vm.expectRevert(); // NODE_OPERATOR lacks the pause role until granted; grant then pause.
        composite.pauseSupply();

        _grantRoleViaTimelock(address(composite), composite.SUPPLY_PAUSE_ROLE(), NODE_OPERATOR);
        vm.prank(NODE_OPERATOR);
        composite.pauseSupply();

        bytes[] memory perChild = _emptyPerChild(2);
        vm.prank(USER1);
        vm.expectRevert(CompositeStrategy.SupplyFailed.selector);
        composite.supply{value: 4 ether}(address(0), 1 ether, abi.encode(perChild));
    }
}

interface IChildLike {
    function wstethOf(address user) external view returns (uint256);
    function isFeaturePaused(bytes32 featureId) external view returns (bool);
    function SUPPLY_FEATURE() external view returns (bytes32);
    function SUPPLY_RESUME_ROLE() external view returns (bytes32);
    function resumeSupply() external;
}

interface IERC20Like {
    function balanceOf(address) external view returns (uint256);
}
