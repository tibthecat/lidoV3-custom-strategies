// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {StvStrategyPoolHarness} from "test/utils/StvStrategyPoolHarness.sol";

import {StvStETHPool} from "../../src/StvStETHPool.sol";
import {WithdrawalQueue} from "../../src/WithdrawalQueue.sol";
import {SymbioticStrategyFactory} from "../../src/factories/SymbioticStrategyFactory.sol";
import {IStrategy} from "../../src/interfaces/IStrategy.sol";
import {ISymbioticVault} from "../../src/interfaces/symbiotic/ISymbioticVault.sol";
import {SymbioticStrategy} from "../../src/strategy/SymbioticStrategy.sol";

import {AllowList} from "../../src/AllowList.sol";

/**
 * @title SymbioticIntegrationTest
 * @notice Mainnet-fork integration test for SymbioticStrategy, mirroring AaveIntegrationTest's shape
 *         (real Lido core via _initializeCore(), StvStrategyPoolHarness), but exercising Symbiotic's
 *         asynchronous, epoch-bounded deposit -> withdraw -> claim flow against a **real** Symbiotic
 *         Core V1 collateral vault.
 * @dev The vault is the Gauntlet Restaked wstETH vault. Verified on-chain (2026-08-12):
 *        - collateral() == canonical mainnet wstETH,
 *        - epochDuration() == 7 days,
 *        - depositWhitelist() == false and isDepositLimit() == false (open deposits),
 *        - a slasher is wired.
 *      This is where the four mutating vault functions (deposit/withdraw/claim) get their real
 *      verification — the unit suite proves the strategy logic against a mock, this proves the ABI is
 *      faithful to the deployed contract.
 *
 *      Unlike Mellow's redeem queue (settles on the next oracle report, ~seconds in test), Symbiotic's
 *      exit is bounded by the vault's epoch clock: a withdrawal requested in epoch E is claimable once
 *      the vault reaches epoch E+2, i.e. after warping two full 7-day epochs. `claim` depends only on
 *      block.timestamp, so it needs no Lido oracle refresh — but the pool-level burn leg after a ~14-day
 *      warp does, so we re-apply a vault report before it (same idea as MellowIntegrationTest's
 *      _finalizeWithdrawalQueue).
 *
 *      Run: just -E .env.mainnet.local test-integration symbiotic.test.sol   (needs a mainnet fork).
 */
contract SymbioticIntegrationTest is StvStrategyPoolHarness {
    address public constant WSTETH = 0x7f39C581F595B53c5cb19bD0b3f8dA6c935E2Ca0;
    /// @notice Gauntlet Restaked wstETH — Symbiotic Core V1 collateral vault on mainnet.
    address public constant SYMBIOTIC_VAULT = 0xc10A7f0AC6E3944F4860eE97a937C51572e3a1Da;

    ISymbioticVault public symbioticVault = ISymbioticVault(SYMBIOTIC_VAULT);

    SymbioticStrategy public symbioticStrategy;
    StvStETHPool public pool;
    WithdrawalQueue public withdrawalQueue;

    WrapperContext public ctx;

    address public user1StrategyCallForwarder;

    function isValidBlock() internal view returns (bool) {
        return block.chainid == 1 && block.number >= 24684689;
    }

    /// @dev Overrides the harness seam to wire SYMBIOTIC: deploys a SymbioticStrategyFactory pinned to
    ///      the real vault. Kept out of the base harness so its locals never enter the shared
    ///      _deployWrapperSystem frame (which would hit stack-too-deep under via_ir), matching the
    ///      LENDING_ROUTER precedent. `deployParams` carries the allow-list flag.
    function _selectStrategyFactory(StrategyKind strategyKind, bytes memory deployParams)
        internal
        override
        returns (address strategyFactoryAddress, bytes memory strategyDeployBytes)
    {
        if (strategyKind != StrategyKind.SYMBIOTIC) {
            return super._selectStrategyFactory(strategyKind, deployParams);
        }

        bool allowListEnabled = abi.decode(deployParams, (bool));
        strategyDeployBytes = abi.encode(allowListEnabled);
        strategyFactoryAddress = address(new SymbioticStrategyFactory(SYMBIOTIC_VAULT));
    }

    /// @dev The strategy's DEFAULT_ADMIN_ROLE is held by the pool's TimelockController (Factory calls
    /// strategy.initialize(timelock, emergencyCommittee)); timelockMinDelaySeconds is 0 here, so
    /// schedule+execute in one block works.
    function _grantStrategyRoleViaTimelock(bytes32 role, address account) internal {
        bytes memory data = abi.encodeWithSignature("grantRole(bytes32,address)", role, account);
        vm.startPrank(NODE_OPERATOR);
        ctx.timelock.schedule(address(symbioticStrategy), 0, data, bytes32(0), bytes32(0), 0);
        ctx.timelock.execute(address(symbioticStrategy), 0, data, bytes32(0), bytes32(0));
        vm.stopPrank();
    }

    /// @dev Re-apply a vault report after a long warp so the pool's collateralization view is fresh
    /// before pool-level operations (burn / withdrawal). Mirrors the refresh in
    /// MellowIntegrationTest._finalizeWithdrawalQueue.
    function _refreshVaultReport() internal {
        core.applyVaultReport(address(pool.VAULT()), pool.totalAssets(), 0, pool.DASHBOARD().liabilityShares(), 0);
    }

    function setUp() public {
        if (!isValidBlock()) vm.skip(true);
        _initializeCore();

        ctx = _deployStvStETHPool(true, 0, 0, StrategyKind.SYMBIOTIC, abi.encode(false));
        pool = StvStETHPool(payable(ctx.pool));
        vm.label(address(pool), "WrapperProxy");
        vm.label(SYMBIOTIC_VAULT, "GauntletRestakedWstETH");

        strategy = IStrategy(ctx.strategy);
        symbioticStrategy = SymbioticStrategy(payable(ctx.strategy));

        user1StrategyCallForwarder = address(symbioticStrategy.getStrategyCallForwarderAddress(USER1));
        vm.label(user1StrategyCallForwarder, "User1StrategyCallForwarder");

        withdrawalQueue = pool.WITHDRAWAL_QUEUE();

        // Same as the Aave strategy: SUPPLY_FEATURE is unpaused on the proxy (the constructor's
        // _pauseFeature runs on the implementation, and initialize() does not re-pause), so supply
        // works out of the box. Grant SUPPLY_PAUSE_ROLE to NODE_OPERATOR only so the pause test can
        // pause it (emergencyCommittee is address(0) here, so initialize() grants no role itself).
        _grantStrategyRoleViaTimelock(symbioticStrategy.SUPPLY_PAUSE_ROLE(), NODE_OPERATOR);
    }

    function testRevertIfUserIsNotAllowlisted() public {
        if (!isValidBlock()) vm.skip(true);
        vm.prank(USER1);
        vm.expectRevert(abi.encodeWithSelector(AllowList.NotAllowListed.selector, USER1));
        pool.depositETH{value: 1 ether}(USER1, address(0));
    }

    function testRevertSupplyWhilePaused() public {
        if (!isValidBlock()) vm.skip(true);

        vm.prank(NODE_OPERATOR);
        symbioticStrategy.pauseSupply();

        vm.prank(USER1);
        vm.expectRevert(SymbioticStrategy.SupplyFailed.selector);
        symbioticStrategy.supply{value: 1 ether}(address(0), 0, new bytes(0));
    }

    function testSupplyDepositsIntoVault() public {
        if (!isValidBlock()) vm.skip(true);
        uint256 depositAmount = 1 ether;

        core.increaseBufferedEther(steth.totalSupply() * 1 / 100);

        uint256 wstethToMint = pool.remainingMintingCapacitySharesOf(USER1, depositAmount);
        assertGt(wstethToMint, 0);

        uint256 vaultActiveBefore = symbioticVault.activeBalanceOf(user1StrategyCallForwarder);

        vm.prank(USER1);
        uint256 stv = symbioticStrategy.supply{value: depositAmount}(address(0), wstethToMint, new bytes(0));

        assertGt(stv, 0, "stv should be minted on deposit");
        assertEq(symbioticStrategy.stvOf(USER1), stv);
        assertEq(symbioticStrategy.mintedStethSharesOf(USER1), wstethToMint, "pool debt equals minted wstETH");

        // The minted wstETH landed in the real vault as active balance for the forwarder, and
        // wstethOf reads that live balance (1 wei tolerance for the vault's share<->stake rounding).
        uint256 credited = symbioticVault.activeBalanceOf(user1StrategyCallForwarder) - vaultActiveBefore;
        assertApproxEqAbs(credited, wstethToMint, 1, "vault active balance should track the deposit");
        assertApproxEqAbs(symbioticStrategy.wstethOf(USER1), wstethToMint, 1, "wstethOf reads live active balance");
        assertEq(wsteth.balanceOf(user1StrategyCallForwarder), 0, "no loose wstETH left at the forwarder");
    }

    function testEpochBoundedExitRoundTrip() public {
        if (!isValidBlock()) vm.skip(true);
        uint256 depositAmount = 1 ether;

        core.increaseBufferedEther(steth.totalSupply() * 1 / 100);

        uint256 wstethToMint = pool.remainingMintingCapacitySharesOf(USER1, depositAmount);

        vm.prank(USER1);
        symbioticStrategy.supply{value: depositAmount}(address(0), wstethToMint, new bytes(0));

        uint256 position = symbioticStrategy.wstethOf(USER1);
        assertGt(position, 0);

        // Queue the withdrawal of the whole position out of the vault.
        vm.prank(USER1);
        bytes32 requestId = symbioticStrategy.requestExitByWsteth(position, new bytes(0));

        // Active balance is gone immediately, but the wstETH is queued in the vault — not yet at the
        // forwarder, and not yet claimable in the same epoch.
        assertApproxEqAbs(symbioticStrategy.wstethOf(USER1), 0, 1, "active balance queued out");
        assertEq(wsteth.balanceOf(user1StrategyCallForwarder), 0, "nothing claimed yet");
        assertFalse(symbioticStrategy.isClaimable(requestId), "not claimable in the request epoch");

        // Finalizing before the epoch elapses must revert.
        vm.prank(USER1);
        vm.expectRevert(SymbioticStrategy.NotYetClaimable.selector);
        symbioticStrategy.finalizeRequestExit(requestId);

        // Advance two full epochs so the withdrawal bucket matures on the real vault clock.
        vm.warp(block.timestamp + 2 * symbioticVault.epochDuration());
        assertTrue(symbioticStrategy.isClaimable(requestId), "claimable after two epochs");

        vm.prank(USER1);
        symbioticStrategy.finalizeRequestExit(requestId);

        // The real vault paid the wstETH back to the forwarder.
        uint256 claimed = wsteth.balanceOf(user1StrategyCallForwarder);
        assertApproxEqAbs(claimed, position, 2, "claimed wstETH back to the forwarder");

        // Finalizing twice must fail — the request is not replayable.
        vm.prank(USER1);
        vm.expectRevert(SymbioticStrategy.ExitAlreadyFinalized.selector);
        symbioticStrategy.finalizeRequestExit(requestId);

        // The recovered wstETH repays the pool debt — the congruent round trip that is the whole point
        // of the strategy. Refresh the vault report first, since we warped ~14 days.
        _refreshVaultReport();

        uint256 mintedStethShares = symbioticStrategy.mintedStethSharesOf(USER1);
        uint256 stvBalance = symbioticStrategy.stvOf(USER1);

        // wstETH -> stETH -> shares round-tripping leaves a dust residual, which must be passed as the
        // rebalance amount or the pool's collateralization invariant blocks the withdrawal.
        uint256 wstethToBurn = Math.min(mintedStethShares, claimed);
        uint256 sharesAfterUnwrapping = steth.getSharesByPooledEth(steth.getPooledEthByShares(wstethToBurn));
        uint256 stethSharesToRebalance =
            mintedStethShares > sharesAfterUnwrapping ? mintedStethShares - sharesAfterUnwrapping : 0;

        vm.startPrank(USER1);
        symbioticStrategy.burnWsteth(wstethToBurn);
        symbioticStrategy.requestWithdrawalFromPool(USER1, stvBalance, stethSharesToRebalance);
        vm.stopPrank();

        assertLt(symbioticStrategy.mintedStethSharesOf(USER1), mintedStethShares, "burn reduced the pool debt");
        assertEq(symbioticStrategy.stvOf(USER1), 0, "all stv left the forwarder");
    }
}
