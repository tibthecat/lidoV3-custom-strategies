// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {StvStrategyPoolHarness} from "test/utils/StvStrategyPoolHarness.sol";

import {AllowList} from "../../src/AllowList.sol";
import {StvStETHPool} from "../../src/StvStETHPool.sol";
import {WithdrawalQueue} from "../../src/WithdrawalQueue.sol";
import {IStrategy} from "../../src/interfaces/IStrategy.sol";
import {IMorpho, Id, MarketParams} from "../../src/interfaces/morpho/IMorpho.sol";
import {MockSwapAdapter} from "../../src/mock/aave/MockSwapAdapter.sol";
import {MorphoLeverageStrategy} from "../../src/strategy/MorphoLeverageStrategy.sol";

/**
 * @title MorphoLeverageIntegrationTest
 * @notice Integration test for MorphoLeverageStrategy against the REAL Morpho Blue singleton on a
 *         mainnet fork, deployed end-to-end through Factory (like AaveIntegrationTest) on top of a
 *         real Lido core (CoreHarness via CORE_LOCATOR_ADDRESS). The build leg mints real wstETH
 *         through the pool and supplies it to a real Morpho wstETH/WETH market; the unwind leg swaps
 *         via a MockSwapAdapter (the one piece the task allows mocking — a concrete adapter is out of
 *         scope), seeded with WETH so the unwind can settle.
 * @dev Run:  just -E .env.mainnet.local test-integration morpho-leverage.test.sol
 *
 *      The market this exercises is not knowable from constants alone — a Morpho market is a
 *      (loan, collateral, oracle, irm, lltv) tuple and the oracle is market-specific. Supply it via
 *      env, easiest first:
 *        MORPHO_MARKET_ID      (a wstETH/WETH market id; oracle/irm/lltv are read off Morpho), OR
 *        MORPHO_MARKET_ORACLE  (the wstETH/WETH market's oracle)
 *          + MORPHO_MARKET_IRM  (default: mainnet adaptive-curve IRM)
 *          + MORPHO_MARKET_LLTV (default: 0.945e18)
 *      If nothing is set or the resulting market has never been created on-chain, the whole suite
 *      skips rather than reporting a misleading failure.
 */
contract MorphoLeverageIntegrationTest is StvStrategyPoolHarness {
    address public constant WSTETH = 0x7f39C581F595B53c5cb19bD0b3f8dA6c935E2Ca0;
    address public constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address public constant MORPHO = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;
    address public constant DEFAULT_IRM = 0x870aC11D48B15DB9a138Cf899d20F13F79Ba00BC;
    uint256 public constant DEFAULT_LLTV = 0.945e18;
    uint256 public constant MIN_HEALTH_FACTOR_WAD = 1.05e18;

    MorphoLeverageStrategy public morphoStrategy;
    StvStETHPool public pool;
    WithdrawalQueue public withdrawalQueue;
    MockSwapAdapter public swapAdapter;

    WrapperContext public ctx;

    address public marketOracle;
    address public marketIrm;
    uint256 public marketLltv;

    function isValidBlock() internal view returns (bool) {
        return block.chainid == 1 && block.number >= 24684689;
    }

    /// @dev Resolves the target market from env. Easiest: set MORPHO_MARKET_ID to the market's id
    /// (copy it from the Morpho app) and the oracle/irm/lltv are read straight off Morpho on the
    /// fork. Otherwise fall back to MORPHO_MARKET_ORACLE (+ optional IRM/LLTV) and the standard
    /// WETH/wstETH tuple.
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

    function _grantStrategyRoleViaTimelock(bytes32 role, address account) internal {
        bytes memory data = abi.encodeWithSignature("grantRole(bytes32,address)", role, account);
        vm.startPrank(NODE_OPERATOR);
        ctx.timelock.schedule(address(morphoStrategy), 0, data, bytes32(0), bytes32(0), 0);
        ctx.timelock.execute(address(morphoStrategy), 0, data, bytes32(0), bytes32(0));
        vm.stopPrank();
    }

    function setUp() public {
        // Early-return (not vm.skip) when there's nothing to set up: a vm.skip() in setUp AFTER real
        // work (core init) is reported by Foundry as a failure, not a skip. Each test skips itself
        // cleanly at its own top instead.
        if (!isValidBlock()) return;
        _initializeCore();

        _resolveMarket();
        if (!_marketReady()) return;

        // Fixed-rate WETH<->wstETH swap for the unwind leg, priced off the live wstETH rate and
        // seeded with WETH so swaps settle. A real deployment wires a genuine DEX/aggregator adapter.
        uint256 priceRay = wsteth.stEthPerToken() * 1e9; // stETH(=~WETH) per wstETH, 1e18 -> 1e27
        swapAdapter = new MockSwapAdapter(WETH, WSTETH, priceRay);
        deal(WETH, address(swapAdapter), 1000 ether);

        MorphoLeverageDeployParams memory p = MorphoLeverageDeployParams({
            morpho: MORPHO,
            weth: WETH,
            swapAdapter: address(swapAdapter),
            minHealthFactorWad: MIN_HEALTH_FACTOR_WAD,
            marketLoanToken: WETH,
            marketCollateralToken: WSTETH,
            marketOracle: marketOracle,
            marketIrm: marketIrm,
            marketLltv: marketLltv,
            allowListEnabled: false
        });

        ctx = _deployStvStETHPool(true, 0, 0, StrategyKind.MORPHO_LEVERAGE, abi.encode(p));
        pool = StvStETHPool(payable(ctx.pool));
        strategy = IStrategy(ctx.strategy);
        morphoStrategy = MorphoLeverageStrategy(payable(ctx.strategy));
        withdrawalQueue = pool.WITHDRAWAL_QUEUE();

        // Unlike the Aave strategies, this one genuinely ships paused on the proxy (pause happens in
        // initialize(), not the constructor). Going live is a timelock action: grant the resume roles
        // and resume both features. emergencyCommittee is address(0) here, so no role is pre-granted.
        _grantStrategyRoleViaTimelock(morphoStrategy.SUPPLY_RESUME_ROLE(), NODE_OPERATOR);
        _grantStrategyRoleViaTimelock(morphoStrategy.LEVERAGE_RESUME_ROLE(), NODE_OPERATOR);
        _grantStrategyRoleViaTimelock(morphoStrategy.SUPPLY_PAUSE_ROLE(), NODE_OPERATOR);
        vm.startPrank(NODE_OPERATOR);
        morphoStrategy.resumeSupply();
        morphoStrategy.resumeLeverage();
        vm.stopPrank();
    }

    /// @dev Proves the pause fix end-to-end: the strategy ships paused on the proxy, so a supply
    /// before resume reverts. (Here we re-pause to observe it, since setUp resumes.)
    function testRevertSupplyWhilePaused() public {
        if (!isValidBlock() || !_marketReady()) {
            vm.skip(true);
            return;
        }

        vm.prank(NODE_OPERATOR);
        morphoStrategy.pauseSupply();

        vm.prank(USER1);
        vm.expectRevert(MorphoLeverageStrategy.SupplyFailed.selector);
        morphoStrategy.supply{value: 1 ether}(address(0), 0, new bytes(0));
    }

    function testNormalSupplyFlow() public {
        if (!isValidBlock() || !_marketReady()) {
            vm.skip(true);
            return;
        }
        uint256 depositAmount = 1 ether;

        core.increaseBufferedEther(steth.totalSupply() * 1 / 100);
        uint256 wstethToMint = pool.remainingMintingCapacitySharesOf(USER1, depositAmount);

        vm.prank(USER1);
        uint256 stv = morphoStrategy.supply{value: depositAmount}(address(0), wstethToMint, new bytes(0));

        assertGt(stv, 0, "stv should be minted on deposit");
        assertEq(morphoStrategy.stvOf(USER1), stv);
        assertEq(morphoStrategy.mintedStethSharesOf(USER1), wstethToMint);
        // Morpho collateral tracks the supplied wstETH 1:1 (raw balance, no rebasing).
        assertApproxEqAbs(morphoStrategy.wstethOf(USER1), wstethToMint, 1, "collateral should track supplied wsteth");
        assertEq(morphoStrategy.wstethOf(address(morphoStrategy)), 0, "no residue on strategy");
    }

    /// @dev Opens a base position and builds a modest 1-WETH leverage loop for USER1, with the build
    /// post-conditions asserted. Shared by the partial-unwind and full-close tests.
    function _buildLeveredPosition() internal {
        core.increaseBufferedEther(steth.totalSupply() * 5 / 100);

        uint256 baseEth = 2 ether;
        uint256 base = pool.remainingMintingCapacitySharesOf(USER1, baseEth);
        vm.prank(USER1);
        morphoStrategy.supply{value: baseEth}(address(0), base, new bytes(0));

        uint256 borrowWeth = 1 ether;
        uint256 levered = pool.remainingMintingCapacitySharesOf(USER1, borrowWeth);
        MorphoLeverageStrategy.LeverageParams memory pb = MorphoLeverageStrategy.LeverageParams({
            borrowWeth: borrowWeth,
            wstethToMintFromBorrow: levered,
            wstethToSwap: 0,
            minSwapOut: 0,
            minCollateralAfter: base + levered,
            // Debt is reported as shares rounded UP to assets, so it can read 1 wei above the raw
            // borrow; give the post-condition a rounding tolerance (still a tight, meaningful gate).
            maxDebtAfter: borrowWeth + 1e9,
            deadline: block.timestamp
        });
        vm.prank(USER1);
        morphoStrategy.supplyLeveraged(address(0), 0, pb);

        assertApproxEqAbs(morphoStrategy.wstethOf(USER1), base + levered, 2, "collateral = base + levered");
        assertApproxEqAbs(morphoStrategy.debtWethOf(USER1), borrowWeth, 1, "debt equals borrow");
        assertGt(morphoStrategy.healthFactorOf(USER1), 1e18, "levered position healthy");
        assertEq(morphoStrategy.wstethOf(address(morphoStrategy)), 0, "no wstETH residue");
    }

    function testBuildAndPartialUnwind() public {
        if (!isValidBlock() || !_marketReady()) {
            vm.skip(true);
            return;
        }

        _buildLeveredPosition();

        // Partial deleverage: repay ~half and withdraw a matching chunk, exercising the whole
        // repay-callback -> withdrawCollateral -> swap -> settle path against the real market. (A full
        // close needs the close-all/by-shares path — see testBuildAndFullClose.)
        uint256 debtBefore = morphoStrategy.debtWethOf(USER1);
        uint256 collBefore = morphoStrategy.wstethOf(USER1);

        uint256 repayWeth = debtBefore / 2;
        uint256 swap = (repayWeth * 1e27 / (wsteth.stEthPerToken() * 1e9)) * 105 / 100; // gross up for fee+margin
        uint256 withdraw = swap + 0.2 ether; // withdraw a bit more than swapped; remainder returns as wstETH

        MorphoLeverageStrategy.LeverageParams memory pu = MorphoLeverageStrategy.LeverageParams({
            borrowWeth: repayWeth,
            wstethToMintFromBorrow: 0,
            wstethToSwap: swap,
            minSwapOut: repayWeth,
            minCollateralAfter: 0,
            maxDebtAfter: debtBefore, // debt only goes down
            deadline: block.timestamp
        });
        vm.prank(USER1);
        morphoStrategy.unwind(withdraw, pu);

        assertLt(morphoStrategy.debtWethOf(USER1), debtBefore, "debt reduced");
        assertGt(morphoStrategy.debtWethOf(USER1), 0, "partial: some debt remains");
        assertApproxEqAbs(morphoStrategy.wstethOf(USER1), collBefore - withdraw, 2, "collateral reduced by withdrawal");
        // The strategy retains nothing — unwind() asserts this internally, re-checked here.
        assertEq(morphoStrategy.wstethOf(address(morphoStrategy)), 0, "no wstETH residue after unwind");
        assertGt(wsteth.balanceOf(_forwarder()), 0, "un-swapped wstETH returned to forwarder");
    }

    /// @dev The close-all path (borrowWeth == max): repays the full position by shares — the only way
    /// to clear a Morpho debt to zero — then withdraws all collateral (healthy once debt is 0).
    function testBuildAndFullClose() public {
        if (!isValidBlock() || !_marketReady()) {
            vm.skip(true);
            return;
        }

        _buildLeveredPosition();

        uint256 debtBefore = morphoStrategy.debtWethOf(USER1);
        uint256 collBefore = morphoStrategy.wstethOf(USER1);
        uint256 swap = (debtBefore * 1e27 / (wsteth.stEthPerToken() * 1e9)) * 105 / 100; // gross up for fee+margin

        MorphoLeverageStrategy.LeverageParams memory pu = MorphoLeverageStrategy.LeverageParams({
            borrowWeth: type(uint256).max, // close-all
            wstethToMintFromBorrow: 0,
            wstethToSwap: swap,
            minSwapOut: debtBefore,
            minCollateralAfter: 0,
            maxDebtAfter: 0, // fully closed
            deadline: block.timestamp
        });
        vm.prank(USER1);
        morphoStrategy.unwind(collBefore, pu);

        assertEq(morphoStrategy.debtWethOf(USER1), 0, "debt fully closed");
        assertEq(morphoStrategy.wstethOf(USER1), 0, "all collateral withdrawn");
        assertEq(morphoStrategy.wstethOf(address(morphoStrategy)), 0, "no wstETH residue after full close");
        assertGt(wsteth.balanceOf(_forwarder()), 0, "un-swapped wstETH returned to forwarder");
    }

    function _forwarder() internal view returns (address) {
        return address(morphoStrategy.getStrategyCallForwarderAddress(USER1));
    }
}
