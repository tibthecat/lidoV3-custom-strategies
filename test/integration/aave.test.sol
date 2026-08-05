// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {StvStrategyPoolHarness} from "test/utils/StvStrategyPoolHarness.sol";

import {StvStETHPool} from "../../src/StvStETHPool.sol";
import {WithdrawalQueue} from "../../src/WithdrawalQueue.sol";
import {IStrategy} from "../../src/interfaces/IStrategy.sol";
import {AaveStrategy} from "../../src/strategy/AaveStrategy.sol";

import {AllowList} from "../../src/AllowList.sol";

/**
 * @title AaveIntegrationTest
 * @notice Phase 2 integration test for AaveStrategy, mirroring MellowIntegrationTest's shape
 *         (mainnet fork, _initializeCore(), StvStrategyPoolHarness), but exercising Aave's
 *         synchronous supply -> withdraw flow rather than Mellow's async deposit/redeem queues.
 * @dev Requires a mainnet fork to run — the wstETH reserve on Aave v3, and the pool/aToken
 *      addresses below, only exist on mainnet:
 *        just test-integration aave.test.sol
 *      (equivalent to `forge test 'test/integration/aave.test.sol' --fork-url $RPC_URL -vv`,
 *      per the repo's justfile — this always forks at the latest block via RPC_URL, so the
 *      isValidBlock() floor below is a minimum-safety check, not a pinned exact block, matching
 *      MellowIntegrationTest's convention.)
 */
contract AaveIntegrationTest is StvStrategyPoolHarness {
    address public constant WSTETH = 0x7f39C581F595B53c5cb19bD0b3f8dA6c935E2Ca0;
    address public constant AAVE_POOL = 0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2;
    address public constant A_WSTETH = 0x0B925eD163218f6662a35e0f0371Ac234f9E9371;

    AaveStrategy public aaveStrategy;
    StvStETHPool public pool;
    WithdrawalQueue public withdrawalQueue;

    WrapperContext public ctx;

    address public user1StrategyCallForwarder;

    function isValidBlock() internal view returns (bool) {
        return block.chainid == 1 && block.number >= 24684689;
    }

    /// @dev The strategy's DEFAULT_ADMIN_ROLE is held by the pool's TimelockController, not
    /// NODE_OPERATOR directly (see Factory.sol: strategy.initialize(timelock, emergencyCommittee)).
    /// timelockMinDelaySeconds is 0 in this harness, so schedule+execute in the same block works.
    function _grantStrategyRoleViaTimelock(bytes32 role, address account) internal {
        bytes memory data = abi.encodeWithSignature("grantRole(bytes32,address)", role, account);
        vm.startPrank(NODE_OPERATOR);
        ctx.timelock.schedule(address(aaveStrategy), 0, data, bytes32(0), bytes32(0), 0);
        ctx.timelock.execute(address(aaveStrategy), 0, data, bytes32(0), bytes32(0));
        vm.stopPrank();
    }

    function setUp() public {
        if (!isValidBlock()) vm.skip(true);
        _initializeCore();

        ctx = _deployStvStETHPool(true, 0, 0, StrategyKind.AAVE, abi.encode(AAVE_POOL, A_WSTETH, false));
        pool = StvStETHPool(payable(ctx.pool));
        vm.label(address(pool), "WrapperProxy");

        strategy = IStrategy(ctx.strategy);
        aaveStrategy = AaveStrategy(address(strategy));

        user1StrategyCallForwarder = address(aaveStrategy.getStrategyCallForwarderAddress(USER1));
        vm.label(user1StrategyCallForwarder, "User1StrategyCallForwarder");

        withdrawalQueue = pool.WITHDRAWAL_QUEUE();

        // SUPPLY_FEATURE is unpaused by default on the strategy proxy: the constructor's
        // _pauseFeature(SUPPLY_FEATURE) runs on the implementation, not the proxy, and
        // initialize() does not pause it (same as the GGV/Mellow strategies, whose tests likewise
        // supply without any resume). So supply works out of the box — no resume needed. We grant
        // SUPPLY_PAUSE_ROLE to NODE_OPERATOR only so testRevertSupplyWhilePaused can pause it.
        // (emergencyCommittee is address(0) in this harness, so initialize() grants no role itself.)
        _grantStrategyRoleViaTimelock(aaveStrategy.SUPPLY_PAUSE_ROLE(), NODE_OPERATOR);
    }

    function testRevertIfUserIsNotAllowlisted() public {
        if (!isValidBlock()) vm.skip(true);
        uint256 depositAmount = 1 ether;
        vm.prank(USER1);
        vm.expectRevert(abi.encodeWithSelector(AllowList.NotAllowListed.selector, USER1));
        pool.depositETH{value: depositAmount}(USER1, address(0));
    }

    function testRevertSupplyWhilePaused() public {
        if (!isValidBlock()) vm.skip(true);

        vm.prank(NODE_OPERATOR);
        aaveStrategy.pauseSupply();

        vm.prank(USER1);
        vm.expectRevert(AaveStrategy.SupplyFailed.selector);
        aaveStrategy.supply{value: 1 ether}(address(0), 0, new bytes(0));
    }

    function testNormalSupplyFlow() public {
        if (!isValidBlock()) vm.skip(true);
        uint256 depositAmount = 1 ether;

        core.increaseBufferedEther(steth.totalSupply() * 1 / 100);

        uint256 wstethToMint = pool.remainingMintingCapacitySharesOf(USER1, depositAmount);

        vm.prank(USER1);
        uint256 stv = aaveStrategy.supply{value: depositAmount}(address(0), wstethToMint, new bytes(0));

        assertGt(stv, 0, "stv should be minted on deposit");
        assertEq(aaveStrategy.stvOf(USER1), stv);
        assertEq(aaveStrategy.mintedStethSharesOf(USER1), wstethToMint);

        // aWSTETH is minted 1:1 with the wstETH supplied to Aave at supply time.
        assertApproxEqAbs(aaveStrategy.wstethOf(USER1), wstethToMint, 1, "aWSTETH balance should track minted wsteth");
    }

    function testSupplyThenExitRoundTrip() public {
        if (!isValidBlock()) vm.skip(true);
        uint256 depositAmount = 1 ether;

        core.increaseBufferedEther(steth.totalSupply() * 1 / 100);

        uint256 wstethToMint = pool.remainingMintingCapacitySharesOf(USER1, depositAmount);

        vm.prank(USER1);
        aaveStrategy.supply{value: depositAmount}(address(0), wstethToMint, new bytes(0));

        uint256 wstethBalance = aaveStrategy.wstethOf(USER1);
        assertGt(wstethBalance, 0);

        vm.prank(USER1);
        bytes32 requestId = aaveStrategy.requestExitByWsteth(wstethBalance, new bytes(0));

        // Aave's withdraw() is synchronous, so the aWSTETH position should already be gone and
        // the equivalent raw wstETH should already be sitting at the forwarder by the time
        // requestExitByWsteth returns — finalizeRequestExit only needs to close the bookkeeping.
        assertEq(aaveStrategy.wstethOf(USER1), 0, "aWSTETH position should be fully withdrawn");

        vm.prank(USER1);
        aaveStrategy.finalizeRequestExit(requestId);

        // Finalizing twice must fail — the request is not replayable.
        vm.prank(USER1);
        vm.expectRevert(AaveStrategy.ExitAlreadyFinalized.selector);
        aaveStrategy.finalizeRequestExit(requestId);

        uint256 mintedStethShares = aaveStrategy.mintedStethSharesOf(USER1);
        uint256 stvBalance = aaveStrategy.stvOf(USER1);

        // Burning wstETH clears most of the minted stETH-share debt, but wstETH->stETH->shares
        // round-tripping leaves a dust residual (typically ~1 wei). Withdrawing 100% of the
        // position's stv while any minted debt remains would violate StvStETHPool's
        // collateralization invariant (InsufficientReservedBalance), so pass that residual as the
        // rebalance amount — same pattern as MellowIntegrationTest's exit.
        uint256 wstethToBurn = Math.min(mintedStethShares, wstethBalance);
        uint256 stETHAmount = steth.getPooledEthByShares(wstethToBurn);
        uint256 sharesAfterUnwrapping = steth.getSharesByPooledEth(stETHAmount);
        uint256 stethSharesToRebalance = 0;
        if (mintedStethShares > sharesAfterUnwrapping) {
            stethSharesToRebalance = mintedStethShares - sharesAfterUnwrapping;
        }

        vm.startPrank(USER1);
        aaveStrategy.burnWsteth(wstethToBurn);
        aaveStrategy.requestWithdrawalFromPool(USER1, stvBalance, stethSharesToRebalance);
        vm.stopPrank();

        assertLt(aaveStrategy.mintedStethSharesOf(USER1), mintedStethShares, "minted debt should be reduced by burn");
    }
}
