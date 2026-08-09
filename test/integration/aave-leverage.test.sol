// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {StvStrategyPoolHarness} from "test/utils/StvStrategyPoolHarness.sol";

import {StvStETHPool} from "../../src/StvStETHPool.sol";
import {IStrategy} from "../../src/interfaces/IStrategy.sol";
import {IAavePool} from "../../src/interfaces/aave/IAavePool.sol";
import {IAaveVariableDebtToken} from "../../src/interfaces/aave/IAaveVariableDebtToken.sol";
import {IWstETH} from "../../src/interfaces/core/IWstETH.sol";
import {MockSwapAdapter} from "../../src/mock/aave/MockSwapAdapter.sol";
import {AaveLeverageStrategy} from "../../src/strategy/AaveLeverageStrategy.sol";

/// @dev The Pool exposes its addresses provider, which exposes the protocol data provider, which
/// reports a reserve's token addresses and risk configuration. This chain is stable across Aave
/// v3 revisions — unlike the ReserveData struct layout — so the test derives every Aave address
/// and parameter it needs rather than hardcoding them.
interface IAavePoolAddressesProviderLike {
    function ADDRESSES_PROVIDER() external view returns (address);
}

interface IAaveAddressesProviderLike {
    function getPoolDataProvider() external view returns (address);
}

interface IAaveProtocolDataProviderLike {
    function getReserveTokensAddresses(address asset)
        external
        view
        returns (address aTokenAddress, address stableDebtTokenAddress, address variableDebtTokenAddress);

    function getReserveConfigurationData(address asset)
        external
        view
        returns (
            uint256 decimals,
            uint256 ltv,
            uint256 liquidationThreshold,
            uint256 liquidationBonus,
            uint256 reserveFactor,
            bool usageAsCollateralEnabled,
            bool borrowingEnabled,
            bool stableBorrowRateEnabled,
            bool isActive,
            bool isFrozen
        );
}

/**
 * @title AaveLeverageIntegrationTest
 * @notice Exercises AaveLeverageStrategy against the *real* Aave v3 market on a mainnet fork.
 * @dev Every other test for this strategy runs against MockAaveLeveragePool — a fixture written to
 *      model Aave, then tested against itself. This file exists to break that circularity on the
 *      two behaviours the unit tests cannot independently confirm:
 *
 *      1. That Aave really does block an aToken transfer out of an account with outstanding debt
 *         (Pool.finalizeTransfer -> validateHFAndLtv). The unwind used to pull the forwarder's
 *         aWSTETH before repaying, which passed against a plain-ERC20 mock aToken and would have
 *         reverted here. testAaveBlocksCollateralTransferWhileInDebt pins that down directly.
 *      2. That opting the forwarder into E-Mode actually raises its liquidation threshold above the
 *         wstETH reserve's default, using the reserve's own on-chain configuration as the baseline.
 *
 *      Requires a mainnet fork — the wstETH reserve, WETH reserve and E-Mode categories only exist
 *      there, and Aave v3 has no Hoodi deployment:
 *        just -E .env.mainnet.local test-integration aave-leverage.test.sol
 *
 *      The E-Mode category id is the one Aave parameter that cannot be derived by name on-chain
 *      (the accessor for category metadata changed shape across v3.0/3.2/3.4). It defaults to 1 and
 *      is overridable with AAVE_EMODE_CATEGORY_ID; the test asserts the chosen category genuinely
 *      raises the threshold, so a wrong id fails loudly rather than silently testing nothing.
 *
 *      The swap adapter is still MockSwapAdapter, priced off wstETH's real stEthPerToken() and
 *      pre-funded. Real DEX execution is a separate concern (a production ISwapAdapter does not
 *      exist yet); what matters here is that the Aave leg behaves as assumed.
 */
contract AaveLeverageIntegrationTest is StvStrategyPoolHarness {
    address public constant WSTETH = 0x7f39C581F595B53c5cb19bD0b3f8dA6c935E2Ca0;
    address public constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address public constant AAVE_POOL = 0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2;

    uint256 public constant MIN_HEALTH_FACTOR_WAD = 1.05e18;
    uint256 public constant ADAPTER_WETH_LIQUIDITY = 500 ether;

    AaveLeverageStrategy public leverageStrategy;
    StvStETHPool public pool;
    MockSwapAdapter public swapAdapter;

    WrapperContext public ctx;

    address public aWsteth;
    address public debtWeth;
    uint8 public eModeCategoryId;

    /// @dev The wstETH reserve's default liquidation threshold, in bps, read on-chain. E-Mode has
    /// to beat this for the opt-in to have meant anything.
    uint256 public baseLiquidationThresholdBps;

    address public user1Forwarder;

    function isValidBlock() internal view returns (bool) {
        return block.chainid == 1 && block.number >= 24684689;
    }

    function setUp() public {
        if (!isValidBlock()) vm.skip(true);
        _initializeCore();

        _discoverAaveAddresses();

        swapAdapter = new MockSwapAdapter(WETH, WSTETH, IWstETH(WSTETH).stEthPerToken() * 1e9);
        _seedSwapAdapter();

        ctx = _deployStvStETHPool(
            true,
            0,
            0,
            StrategyKind.AAVE_LEVERAGE,
            abi.encode(
                AaveLeverageDeployParams({
                    aavePool: AAVE_POOL,
                    aToken: aWsteth,
                    weth: WETH,
                    debtWeth: debtWeth,
                    swapAdapter: address(swapAdapter),
                    eModeCategoryId: eModeCategoryId,
                    allowListEnabled: false,
                    minHealthFactorWad: MIN_HEALTH_FACTOR_WAD
                })
            )
        );

        pool = StvStETHPool(payable(ctx.pool));
        strategy = IStrategy(ctx.strategy);
        leverageStrategy = AaveLeverageStrategy(payable(ctx.strategy));

        user1Forwarder = address(leverageStrategy.getStrategyCallForwarderAddress(USER1));
        vm.label(user1Forwarder, "User1StrategyCallForwarder");
        vm.label(aWsteth, "aEthwstETH");
        vm.label(debtWeth, "variableDebtEthWETH");
    }

    /// @dev Pool -> addresses provider -> data provider -> reserve token addresses and config.
    function _discoverAaveAddresses() internal {
        address provider = IAavePoolAddressesProviderLike(AAVE_POOL).ADDRESSES_PROVIDER();
        IAaveProtocolDataProviderLike dataProvider =
            IAaveProtocolDataProviderLike(IAaveAddressesProviderLike(provider).getPoolDataProvider());

        (aWsteth,,) = dataProvider.getReserveTokensAddresses(WSTETH);
        (,, debtWeth) = dataProvider.getReserveTokensAddresses(WETH);

        (,, baseLiquidationThresholdBps,,,,,,,) = dataProvider.getReserveConfigurationData(WSTETH);

        eModeCategoryId = uint8(vm.envOr("AAVE_EMODE_CATEGORY_ID", uint256(1)));

        assertTrue(aWsteth != address(0), "could not resolve aWSTETH");
        assertTrue(debtWeth != address(0), "could not resolve variable debt WETH");
        assertGt(baseLiquidationThresholdBps, 0, "could not resolve the wstETH reserve config");
    }

    function _seedSwapAdapter() internal {
        address lp = makeAddr("swapLiquidityProvider");
        deal(WETH, lp, ADAPTER_WETH_LIQUIDITY);

        vm.startPrank(lp);
        IERC20(WETH).approve(address(swapAdapter), ADAPTER_WETH_LIQUIDITY);
        swapAdapter.seedLiquidity(WETH, ADAPTER_WETH_LIQUIDITY);
        vm.stopPrank();
    }

    /// @dev Opens a plain unlevered position: deposit, mint the capacity it unlocks, supply to Aave.
    function _openBasePosition(uint256 ethAmount) internal returns (uint256 wstethSupplied) {
        core.increaseBufferedEther(steth.totalSupply() * 1 / 100);

        wstethSupplied = pool.remainingMintingCapacitySharesOf(user1Forwarder, ethAmount);
        vm.prank(USER1);
        leverageStrategy.supply{value: ethAmount}(address(0), wstethSupplied, new bytes(0));
    }

    function _buildLeverage(uint256 flashBorrowWeth) internal {
        uint256 extraMint = pool.remainingMintingCapacitySharesOf(user1Forwarder, flashBorrowWeth);
        vm.prank(USER1);
        leverageStrategy.supply(address(0), 0, abi.encode(flashBorrowWeth, extraMint));
    }

    // =================================================================================
    // E-MODE
    // =================================================================================

    function testEModeIsAppliedAndRaisesTheLiquidationThreshold() public {
        if (!isValidBlock()) vm.skip(true);

        _openBasePosition(1 ether);

        assertEq(IAavePool(AAVE_POOL).getUserEMode(user1Forwarder), eModeCategoryId, "forwarder should be opted in");

        (,,, uint256 liquidationThreshold,,) = IAavePool(AAVE_POOL).getUserAccountData(user1Forwarder);
        assertGt(
            liquidationThreshold,
            baseLiquidationThresholdBps,
            "E-Mode must beat the reserve default, or AAVE_EMODE_CATEGORY_ID is wrong for this market"
        );
    }

    // =================================================================================
    // THE ORDERING PREMISE
    // =================================================================================

    /**
     * @notice Pins down the assumption the unwind's ordering rests on: real Aave rejects moving
     * collateral out of an account that still owes, even though aTokens present as ordinary ERC20s.
     * @dev A mock aToken without the finalizeTransfer hook lets this through, which is exactly how
     * the original pull-then-repay ordering passed its tests and would have failed on mainnet.
     */
    function testAaveBlocksCollateralTransferWhileInDebt() public {
        if (!isValidBlock()) vm.skip(true);

        _openBasePosition(2 ether);
        _buildLeverage(0.5 ether);

        assertGt(leverageStrategy.debtWethOf(USER1), 0, "the forwarder must actually owe something");

        uint256 collateral = IERC20(aWsteth).balanceOf(user1Forwarder);
        assertGt(collateral, 0);

        vm.prank(user1Forwarder);
        vm.expectRevert();
        IERC20(aWsteth).transfer(makeAddr("thief"), collateral);
    }

    // =================================================================================
    // BUILD / UNWIND ROUND TRIP
    // =================================================================================

    function testBuildLeverageAgainstRealAave() public {
        if (!isValidBlock()) vm.skip(true);

        uint256 baseWsteth = _openBasePosition(2 ether);
        uint256 flashBorrowWeth = 0.5 ether;

        _buildLeverage(flashBorrowWeth);

        assertGt(leverageStrategy.wstethOf(USER1), baseWsteth, "collateral should have grown");
        assertGt(leverageStrategy.debtWethOf(USER1), flashBorrowWeth, "debt covers the loan plus premium");
        assertGe(leverageStrategy.healthFactorOf(USER1), MIN_HEALTH_FACTOR_WAD, "must respect the floor");
    }

    function testUnwindRepaysDebtAgainstRealAave() public {
        if (!isValidBlock()) vm.skip(true);

        _openBasePosition(2 ether);
        _buildLeverage(0.5 ether);

        uint256 debt = leverageStrategy.debtWethOf(USER1);
        uint256 collateral = leverageStrategy.wstethOf(USER1);
        uint256 repayWeth = debt / 2;

        // Sell enough collateral to cover the repayment plus the flash-loan premium and the
        // adapter's fee, with headroom.
        uint256 wstethPerWeth = 1e36 / (IWstETH(WSTETH).stEthPerToken() * 1e9);
        uint256 wstethToSwap = ((repayWeth * wstethPerWeth) / 1e9) * 102 / 100;
        uint256 toWithdraw = wstethToSwap * 2;
        assertLt(toWithdraw, collateral, "test must not try to withdraw more than is posted");

        vm.prank(USER1);
        leverageStrategy.requestExitByWsteth(toWithdraw, abi.encode(repayWeth, wstethToSwap, uint256(0)));

        assertLt(leverageStrategy.debtWethOf(USER1), debt, "debt should be reduced");
        assertLt(leverageStrategy.wstethOf(USER1), collateral, "collateral should be reduced");
        assertGt(IERC20(WSTETH).balanceOf(user1Forwarder), 0, "unswapped remainder returns to the forwarder");
        assertEq(IERC20(WSTETH).balanceOf(address(leverageStrategy)), 0, "strategy must retain no wstETH");
        assertGe(leverageStrategy.healthFactorOf(USER1), MIN_HEALTH_FACTOR_WAD);
    }

    /// @dev Borrow delegation must be spent by the borrow that needed it, leaving the forwarder
    /// with no standing authority for the strategy to draw on later.
    function testBuildLeavesNoStandingDelegationAgainstRealAave() public {
        if (!isValidBlock()) vm.skip(true);

        _openBasePosition(2 ether);
        _buildLeverage(0.5 ether);

        assertEq(
            IAaveVariableDebtToken(debtWeth).borrowAllowance(user1Forwarder, address(leverageStrategy)),
            0,
            "credit delegation must not survive the transaction that used it"
        );
    }
}
