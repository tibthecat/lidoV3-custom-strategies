// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {StvStrategyPoolHarness} from "test/utils/StvStrategyPoolHarness.sol";

import {StvStETHPool} from "../../src/StvStETHPool.sol";
import {CompositeStrategyFactory} from "../../src/factories/CompositeStrategyFactory.sol";
import {MorphoLeverageStrategyFactory} from "../../src/factories/MorphoLeverageStrategyFactory.sol";
import {SymbioticStrategyFactory} from "../../src/factories/SymbioticStrategyFactory.sol";
import {IStrategy} from "../../src/interfaces/IStrategy.sol";
import {IMorpho, Id, MarketParams} from "../../src/interfaces/morpho/IMorpho.sol";
import {ISymbioticVault} from "../../src/interfaces/symbiotic/ISymbioticVault.sol";
import {MockSwapAdapter} from "../../src/mock/aave/MockSwapAdapter.sol";
import {CompositeStrategy} from "../../src/strategy/CompositeStrategy.sol";

/**
 * @title CompositeIntegrationTest
 * @notice Mainnet-fork integration test for CompositeStrategy (Milestone 1 + 2), mirroring
 *         MorphoLeverageIntegrationTest's and SymbioticIntegrationTest's shape (real Lido core via
 *         _initializeCore(), StvStrategyPoolHarness). Composes two live children with genuinely
 *         different yield sources and exit models against the **real** venues:
 *           - child 0: MorphoLeverageStrategy, used UNLEVERAGED ONLY (plain supply()/
 *             requestExitByWsteth() — never supplyLeveraged()/unwind()) against a real Morpho Blue
 *             wstETH/WETH market. Synchronous exit.
 *           - child 1: SymbioticStrategy against the real Gauntlet Restaked wstETH vault
 *             (0xc10A7f0AC6E3944F4860eE97a937C51572e3a1Da, same vault SymbioticIntegrationTest
 *             verifies). Epoch-bounded exit.
 *         at 50/50 weight. This pairing (a real lending venue + real restaking collateral) is closer to
 *         the diversification story the composite proposal is actually for than two same-flavor
 *         lending venues, and — because one child is epoch-bounded — this is also the first REAL-FORK
 *         exercise of the partial-settlement state machine (Milestone 2); the mock-backed unit suite
 *         (CompositeAsync.test.sol) proves the logic, this proves the real venues' ABIs match it.
 * @dev Both children are deployed with their own allowlist DISABLED (constraint 7): only the composite
 *      proxy is allowlisted on the pool by Factory.createPoolFinish, and the composite performs the
 *      depositETH leg itself, so supply works with un-allowlisted children — asserted directly below.
 *
 *      Ship-paused resume is idempotent: the composite and the Morpho child re-pause in initialize();
 *      the Symbiotic child does NOT (its constructor pause never reaches the proxy), so it ships
 *      unpaused. _resumeIfPaused handles both.
 *
 *      The Morpho market is not knowable from constants alone — see MorphoLeverageIntegrationTest's
 *      NatSpec. Resolve it via env, easiest first: MORPHO_MARKET_ID (a wstETH/WETH market id) — if
 *      unset or the market has never been created on-chain, the whole suite skips rather than
 *      reporting a misleading failure. The MockSwapAdapter this test wires for the Morpho child's
 *      constructor is unused plumbing: this test never calls supplyLeveraged()/unwind(), which are the
 *      only paths that touch it.
 *
 *      Run: just -E .env.mainnet.local test-integration composite.test.sol   (needs a mainnet fork).
 */
contract CompositeIntegrationTest is StvStrategyPoolHarness {
    address public constant WSTETH = 0x7f39C581F595B53c5cb19bD0b3f8dA6c935E2Ca0;
    address public constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address public constant MORPHO = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;
    address public constant DEFAULT_IRM = 0x870aC11D48B15DB9a138Cf899d20F13F79Ba00BC;
    uint256 public constant DEFAULT_LLTV = 0.945e18;
    uint256 public constant MIN_HEALTH_FACTOR_WAD = 1.05e18;

    /// @notice Gauntlet Restaked wstETH — Symbiotic Core V1 collateral vault on mainnet (same vault
    ///         SymbioticIntegrationTest verifies on-chain).
    address public constant SYMBIOTIC_VAULT = 0xc10A7f0AC6E3944F4860eE97a937C51572e3a1Da;
    ISymbioticVault public symbioticVault = ISymbioticVault(SYMBIOTIC_VAULT);

    CompositeStrategy public composite;
    StvStETHPool public pool;

    address public child0; // MorphoLeverageStrategy (unleveraged only)
    address public child1; // SymbioticStrategy

    WrapperContext public ctx;

    address public marketOracle;
    address public marketIrm;
    uint256 public marketLltv;

    function isValidBlock() internal view returns (bool) {
        return block.chainid == 1 && block.number >= 24684689;
    }

    /// @dev Resolves the target Morpho market from env — see MorphoLeverageIntegrationTest for the
    ///      full rationale. Easiest: set MORPHO_MARKET_ID to a real wstETH/WETH market's id.
    function _resolveMarket() internal {
        bytes32 marketId = vm.envOr("MORPHO_MARKET_ID", bytes32(0));
        if (marketId != bytes32(0)) {
            MarketParams memory mp = IMorpho(MORPHO).idToMarketParams(Id.wrap(marketId));
            require(
                mp.loanToken == WETH && mp.collateralToken == WSTETH, "MORPHO_MARKET_ID is not a WETH/wstETH market"
            );
            marketOracle = mp.oracle;
            marketIrm = mp.irm;
            marketLltv = mp.lltv;
        } else {
            marketOracle = vm.envOr("MORPHO_MARKET_ORACLE", address(0));
            marketIrm = vm.envOr("MORPHO_MARKET_IRM", DEFAULT_IRM);
            marketLltv = vm.envOr("MORPHO_MARKET_LLTV", DEFAULT_LLTV);
        }
    }

    function _marketReady() internal view returns (bool) {
        if (marketOracle == address(0)) return false;
        Id id = Id.wrap(
            keccak256(
                abi.encode(
                    MarketParams({
                        loanToken: WETH, collateralToken: WSTETH, oracle: marketOracle, irm: marketIrm, lltv: marketLltv
                    })
                )
            )
        );
        return IMorpho(MORPHO).market(id).lastUpdate != 0;
    }

    /// @dev Wires COMPOSITE: a MorphoLeverageStrategy child (real Morpho market, resolved above) and a
    ///      SymbioticStrategy child (real Gauntlet vault), 50/50. Kept out of the base harness so its
    ///      locals never enter the shared _deployWrapperSystem frame (stack-too-deep under via_ir).
    function _selectStrategyFactory(StrategyKind strategyKind, bytes memory deployParams)
        internal
        override
        returns (address strategyFactoryAddress, bytes memory strategyDeployBytes)
    {
        if (strategyKind != StrategyKind.COMPOSITE) {
            return super._selectStrategyFactory(strategyKind, deployParams);
        }

        // Unused plumbing: MorphoLeverageStrategy's constructor requires a non-zero swap adapter, but
        // this test never calls supplyLeveraged()/unwind() — the only paths that touch it.
        address swapAdapter = address(new MockSwapAdapter(WETH, WSTETH, 1e27));

        address[] memory childFactories = new address[](2);
        childFactories[0] = address(
            new MorphoLeverageStrategyFactory(
                MorphoLeverageStrategyFactory.FactoryConfig({
                    morpho: MORPHO,
                    weth: WETH,
                    swapAdapter: swapAdapter,
                    minHealthFactorWad: MIN_HEALTH_FACTOR_WAD,
                    marketLoanToken: WETH,
                    marketCollateralToken: WSTETH,
                    marketOracle: marketOracle,
                    marketIrm: marketIrm,
                    marketLltv: marketLltv
                })
            )
        );
        childFactories[1] = address(new SymbioticStrategyFactory(SYMBIOTIC_VAULT));

        uint16[] memory weights = new uint16[](2);
        weights[0] = 5_000;
        weights[1] = 5_000;

        bytes[] memory childDeployBytes = new bytes[](2);
        childDeployBytes[0] = abi.encode(false); // MorphoLeverageStrategy: allowlist disabled
        childDeployBytes[1] = abi.encode(false); // SymbioticStrategy: allowlist disabled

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
    ///      target is actually paused (SymbioticStrategy ships unpaused; resuming it would revert).
    function _resumeIfPaused(address target) internal {
        if (!IChildLike(target).isFeaturePaused(IChildLike(target).SUPPLY_FEATURE())) return;
        _grantRoleViaTimelock(target, IChildLike(target).SUPPLY_RESUME_ROLE(), NODE_OPERATOR);
        vm.prank(NODE_OPERATOR);
        IChildLike(target).resumeSupply();
    }

    function setUp() public {
        // Early-return (not vm.skip) when there's nothing to set up: a vm.skip() in setUp AFTER real
        // work (core init) is reported by Foundry as a failure, not a skip — see
        // MorphoLeverageIntegrationTest. Each test skips itself cleanly at its own top instead.
        if (!isValidBlock()) return;
        _initializeCore();

        _resolveMarket();
        if (!_marketReady()) return;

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

    function _ready() internal view returns (bool) {
        return isValidBlock() && marketOracle != address(0) && address(composite) != address(0);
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
        if (!_ready()) {
            vm.skip(true);
            return;
        }

        // Only the composite is allowlisted; the children are not.
        assertTrue(pool.isAllowListed(address(composite)), "composite allowlisted");
        assertFalse(pool.isAllowListed(child0), "child0 not allowlisted");
        assertFalse(pool.isAllowListed(child1), "child1 not allowlisted");

        // Supply still works, because the composite (the allowlisted caller) performs depositETH.
        uint256 minted = _supply(USER1, 4 ether);
        assertGt(minted, 0, "minted");
        assertApproxEqAbs(composite.wstethOf(USER1), minted, 4, "composite value ~ minted");
    }

    function testSupplySplitsAcrossMorphoAndSymbiotic() public {
        if (!_ready()) {
            vm.skip(true);
            return;
        }

        uint256 minted = _supply(USER1, 4 ether);
        address fwdC = _fwdC(USER1);

        uint256 bal0 = IChildLike(child0).wstethOf(fwdC);
        uint256 bal1 = IChildLike(child1).wstethOf(fwdC);

        // 50/50 split (allow a few wei of real-venue rounding per child).
        assertApproxEqAbs(bal0, minted / 2, 3, "morpho child ~half");
        assertApproxEqAbs(bal1, minted / 2, 3, "symbiotic child ~half");
        assertApproxEqAbs(bal0 + bal1, minted, 4, "sum ~ minted");
    }

    /// @notice The main new thing this pairing proves: partial settlement against real venues. The
    ///         Morpho leg settles the instant finalize is called; the Symbiotic leg only settles once
    ///         its vault epoch has elapsed, and finalize must NOT revert in between.
    function testPartialSettlementMorphoReadySymbioticNot() public {
        if (!_ready()) {
            vm.skip(true);
            return;
        }

        _supply(USER1, 4 ether);
        uint256 total = composite.wstethOf(USER1);
        assertGt(total, 0, "position");

        vm.prank(USER1);
        bytes32 reqId = composite.requestExitByWsteth(total, "");

        (uint256 settled, uint256 subTotal) = composite.settlementStatusOf(reqId);
        assertEq(subTotal, 2, "both children queued");
        assertEq(settled, 0, "none settled yet");

        // Finalize BEFORE the Symbiotic epoch elapses: the Morpho leg settles, the Symbiotic leg is
        // not claimable yet, and finalize must NOT revert.
        vm.prank(USER1);
        composite.finalizeRequestExit(reqId);
        (settled, subTotal) = composite.settlementStatusOf(reqId);
        assertEq(settled, 1, "only the sync (Morpho) child settled");
        assertEq(subTotal, 2, "epoch (Symbiotic) child still pending");

        address morphoFwd = composite.childForwarderOf(0, USER1);
        address symbioticFwd = composite.childForwarderOf(1, USER1);
        assertGt(wsteth.balanceOf(morphoFwd), 0, "morpho leg already paid out");
        assertEq(wsteth.balanceOf(symbioticFwd), 0, "symbiotic leg not yet claimed");

        // Advance two full epochs (Symbiotic's exit matures at request-epoch + 2) so the withdrawal
        // bucket is claimable on the real vault clock, then finalize again.
        vm.warp(block.timestamp + 2 * symbioticVault.epochDuration());
        vm.prank(USER1);
        composite.finalizeRequestExit(reqId);
        (settled, subTotal) = composite.settlementStatusOf(reqId);
        assertEq(settled, subTotal, "all settled after the epoch elapses");
        assertGt(wsteth.balanceOf(symbioticFwd), 0, "symbiotic leg now paid out");
    }

    function testRevertSupplyWhilePaused() public {
        if (!_ready()) {
            vm.skip(true);
            return;
        }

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
