// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {StvStrategyPoolHarness} from "test/utils/StvStrategyPoolHarness.sol";

import {StvStETHPool} from "../../src/StvStETHPool.sol";
import {WithdrawalQueue} from "../../src/WithdrawalQueue.sol";
import {IStrategy} from "../../src/interfaces/IStrategy.sol";
import {AaveStrategy} from "../../src/strategy/AaveStrategy.sol";
import {MockAavePool} from "../../src/mock/aave/MockAavePool.sol";

import {AllowList} from "../../src/AllowList.sol";

/**
 * @title AaveMockIntegrationTest
 * @notice Fork-portable counterpart to AaveIntegrationTest (test/integration/aave.test.sol).
 *         Exercises the exact same AaveStrategy flows, but against MockAavePool instead of the
 *         real Aave v3 Pool, so it doesn't require a real Aave market on the forked network.
 * @dev Real Aave v3 has no deployment on Hoodi (or most non-mainnet Lido testnets), so
 *      AaveIntegrationTest can only run against a mainnet fork. This test has no such
 *      restriction — it needs only CORE_LOCATOR_ADDRESS for whatever network you fork (real
 *      Lido core), the same requirement GGVTest already runs under on Hoodi:
 *        just -E .env.hoodi.local test-integration "aave-mock.test.sol"
 *      MockAavePool can also be broadcast onto a real testnet as a standing fixture via
 *      script/DeployAaveMock.s.sol, for an actual (non-fork) Hoodi deployment of AaveStrategy.
 */
contract AaveMockIntegrationTest is StvStrategyPoolHarness {
    MockAavePool public mockAavePool;
    AaveStrategy public aaveStrategy;
    StvStETHPool public pool;
    WithdrawalQueue public withdrawalQueue;

    WrapperContext public ctx;

    address public user1StrategyCallForwarder;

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
        _initializeCore();

        mockAavePool = new MockAavePool(address(wsteth));
        vm.label(address(mockAavePool), "MockAavePool");
        vm.label(address(mockAavePool.A_TOKEN()), "MockAToken");

        ctx = _deployStvStETHPool(
            true, 0, 0, StrategyKind.AAVE, abi.encode(address(mockAavePool), address(mockAavePool.A_TOKEN()), false)
        );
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
        uint256 depositAmount = 1 ether;
        vm.prank(USER1);
        vm.expectRevert(abi.encodeWithSelector(AllowList.NotAllowListed.selector, USER1));
        pool.depositETH{value: depositAmount}(USER1, address(0));
    }

    function testRevertSupplyWhilePaused() public {
        vm.prank(NODE_OPERATOR);
        aaveStrategy.pauseSupply();

        vm.prank(USER1);
        vm.expectRevert(AaveStrategy.SupplyFailed.selector);
        aaveStrategy.supply{value: 1 ether}(address(0), 0, new bytes(0));
    }

    function testNormalSupplyFlow() public {
        uint256 depositAmount = 1 ether;

        core.increaseBufferedEther(steth.totalSupply() * 1 / 100);

        uint256 wstethToMint = pool.remainingMintingCapacitySharesOf(USER1, depositAmount);

        vm.prank(USER1);
        uint256 stv = aaveStrategy.supply{value: depositAmount}(address(0), wstethToMint, new bytes(0));

        assertGt(stv, 0, "stv should be minted on deposit");
        assertEq(aaveStrategy.stvOf(USER1), stv);
        assertEq(aaveStrategy.mintedStethSharesOf(USER1), wstethToMint);

        // aWSTETH is minted 1:1 with the wstETH supplied to the mock pool at supply time.
        assertApproxEqAbs(aaveStrategy.wstethOf(USER1), wstethToMint, 1, "aWSTETH balance should track minted wsteth");
    }

    function testSupplyThenExitRoundTrip() public {
        uint256 depositAmount = 1 ether;

        core.increaseBufferedEther(steth.totalSupply() * 1 / 100);

        uint256 wstethToMint = pool.remainingMintingCapacitySharesOf(USER1, depositAmount);

        vm.prank(USER1);
        aaveStrategy.supply{value: depositAmount}(address(0), wstethToMint, new bytes(0));

        uint256 wstethBalance = aaveStrategy.wstethOf(USER1);
        assertGt(wstethBalance, 0);

        vm.prank(USER1);
        bytes32 requestId = aaveStrategy.requestExitByWsteth(wstethBalance, new bytes(0));

        // MockAavePool.withdraw() is synchronous, so the aWSTETH position should already be gone
        // and the equivalent raw wstETH should already be sitting at the forwarder by the time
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
