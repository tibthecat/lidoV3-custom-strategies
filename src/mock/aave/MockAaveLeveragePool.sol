// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {MockAToken} from "./MockAToken.sol";
import {MockVariableDebtToken} from "./MockVariableDebtToken.sol";
import {IAaveFlashLoanSimpleReceiver} from "src/interfaces/aave/IAaveFlashLoanSimpleReceiver.sol";

/**
 * @title MockAaveLeveragePool
 * @notice Aave v3 has no real deployment on Hoodi, so this mirrors MockAavePool's role (the
 * supply/withdraw-only Phase 2 fixture) for the Phase 3 leverage strategy: implements the full
 * surface AaveLeverageStrategy calls (supply/withdraw/borrow/repay/flashLoanSimple/
 * getUserAccountData), backed by MockAToken (wstETH collateral) and MockVariableDebtToken (WETH
 * debt). A separate contract from MockAavePool rather than an extension of it, since the two
 * strategies exercise genuinely different reserve shapes (single wstETH-only reserve vs. a
 * wstETH-collateral/WETH-debt pair) and AaveStrategy's existing tests should keep depending on
 * the simpler single-asset mock unchanged.
 * @dev Deliberately simple:
 *  - Single hardcoded reserve pair: WSTETH as the only collateral asset, WETH as the only
 *    borrowable asset. Real Aave supports many reserves; this mock only needs the two this
 *    strategy touches.
 *  - Fixed price oracle (`WSTETH_PRICE_IN_WETH_RAY`, 27-decimal fixed point) rather than a real
 *    price feed. No interest accrual on either side — a mechanics fixture, not a yield or
 *    market-risk simulator. Real deployment must use Aave's actual oracle and interest rate
 *    model; this mock is only good for exercising the strategy's call sequencing and accounting.
 *  - `getUserAccountData`'s bps fields (ltv/liquidationThreshold) are fixed constants
 *    approximating the real wstETH/ETH market on Aave mainnet at the time of writing, not fetched
 *    from anywhere live.
 */
contract MockAaveLeveragePool {
    using SafeERC20 for IERC20;

    error UnsupportedAsset(address asset);
    error InsufficientLiquidity(uint256 available, uint256 requested);
    error FlashLoanCallbackFailed();

    uint256 public constant VARIABLE_RATE_MODE = 2;

    /// @dev bps, approximating wstETH/WETH's real Aave mainnet risk params at time of writing.
    uint256 public constant LTV_BPS = 7850;
    uint256 public constant LIQUIDATION_THRESHOLD_BPS = 8250;

    /// @dev Fixed wstETH -> WETH price, 1e27 fixed point (Aave "ray"). ~1.15 approximates
    /// wstETH's stETH-accrual premium over ETH at time of writing; a real deployment reads this
    /// from Aave's oracle instead, which will drift over time as stETH accrues rewards.
    uint256 public constant WSTETH_PRICE_IN_WETH_RAY = 1.15e27;

    uint16 public constant FLASHLOAN_PREMIUM_TOTAL = 5; // 0.05%, matches Aave v3 mainnet default

    IERC20 public immutable WSTETH;
    IERC20 public immutable WETH;
    MockAToken public immutable A_WSTETH;
    MockVariableDebtToken public immutable DEBT_WETH;

    constructor(address wsteth_, address weth_) {
        WSTETH = IERC20(wsteth_);
        WETH = IERC20(weth_);
        A_WSTETH = new MockAToken(address(this), "Mock Aave wstETH", "maWstETH");
        DEBT_WETH = new MockVariableDebtToken(address(this), "Mock Aave Variable Debt WETH", "mvdWETH");
    }

    // =================================================================================
    // SUPPLY / WITHDRAW
    // =================================================================================

    function supply(
        address asset,
        uint256 amount,
        address onBehalfOf,
        uint16 /* referralCode */
    )
        external
    {
        if (asset != address(WSTETH)) revert UnsupportedAsset(asset);
        WSTETH.safeTransferFrom(msg.sender, address(this), amount);
        A_WSTETH.mint(onBehalfOf, amount);
    }

    function withdraw(address asset, uint256 amount, address to) external returns (uint256) {
        if (asset != address(WSTETH)) revert UnsupportedAsset(asset);
        A_WSTETH.burn(msg.sender, amount);
        WSTETH.safeTransfer(to, amount);
        return amount;
    }

    // =================================================================================
    // BORROW / REPAY
    // =================================================================================

    /// @dev Borrowed funds are sent to msg.sender, debt is recorded on onBehalfOf — matching real
    /// Aave's credit-delegation semantics (onBehalfOf must have delegated via
    /// DEBT_WETH.approveDelegation(msg.sender, ...) whenever onBehalfOf != msg.sender).
    function borrow(address asset, uint256 amount, uint256 interestRateMode, uint16, address onBehalfOf) external {
        if (asset != address(WETH)) revert UnsupportedAsset(asset);
        interestRateMode; // unused in mock; real Aave v3.2+ only supports variable (2) anyway

        if (msg.sender != onBehalfOf) {
            DEBT_WETH.poolSpendDelegation(onBehalfOf, msg.sender, amount);
        }

        uint256 available = WETH.balanceOf(address(this));
        if (available < amount) revert InsufficientLiquidity(available, amount);

        DEBT_WETH.mint(onBehalfOf, amount);
        WETH.safeTransfer(msg.sender, amount);
    }

    function repay(address asset, uint256 amount, uint256 interestRateMode, address onBehalfOf)
        external
        returns (uint256)
    {
        if (asset != address(WETH)) revert UnsupportedAsset(asset);
        interestRateMode;

        uint256 debt = DEBT_WETH.balanceOf(onBehalfOf);
        uint256 toRepay = amount > debt ? debt : amount;

        WETH.safeTransferFrom(msg.sender, address(this), toRepay);
        DEBT_WETH.burn(onBehalfOf, toRepay);
        return toRepay;
    }

    function setUserUseReserveAsCollateral(address, bool) external {
        // No-op in this mock: the single wstETH reserve is always usable as collateral.
    }

    // =================================================================================
    // FLASH LOAN
    // =================================================================================

    function flashLoanSimple(
        address receiverAddress,
        address asset,
        uint256 amount,
        bytes calldata params,
        uint16 /* referralCode */
    )
        external
    {
        if (asset != address(WETH)) revert UnsupportedAsset(asset);

        uint256 available = WETH.balanceOf(address(this));
        if (available < amount) revert InsufficientLiquidity(available, amount);

        uint256 premium = (amount * FLASHLOAN_PREMIUM_TOTAL) / 10_000;

        WETH.safeTransfer(receiverAddress, amount);

        bool ok = IAaveFlashLoanSimpleReceiver(receiverAddress)
            .executeOperation(address(WETH), amount, premium, msg.sender, params);
        if (!ok) revert FlashLoanCallbackFailed();

        // Pulling amount + premium back is the repayment check, exactly as in real Aave v3
        // (FlashLoanLogic._handleFlashLoanRepayment): it reverts on insufficient balance or
        // allowance. Deliberately no before/after reserve-balance invariant on top of it — the
        // callback is *expected* to borrow WETH from this same reserve to fund the repayment
        // (that is precisely how AaveLeverageStrategy builds leverage), which legitimately leaves
        // the reserve lower than it started. Real Aave imposes no such invariant either.
        WETH.safeTransferFrom(receiverAddress, address(this), amount + premium);
    }

    // =================================================================================
    // ACCOUNT DATA
    // =================================================================================

    /// @dev Base currency here is WETH itself (18 decimals), not USD — simplification vs. real
    /// Aave, which denominates in an 8-decimal USD base. Fine for this mock since the strategy
    /// only ever compares healthFactor against a threshold, never reads the base-currency amounts
    /// as USD.
    function getUserAccountData(address user)
        external
        view
        returns (
            uint256 totalCollateralBase,
            uint256 totalDebtBase,
            uint256 availableBorrowsBase,
            uint256 currentLiquidationThreshold,
            uint256 ltv,
            uint256 healthFactor
        )
    {
        uint256 collateralWsteth = A_WSTETH.balanceOf(user);
        totalCollateralBase = (collateralWsteth * WSTETH_PRICE_IN_WETH_RAY) / 1e27;
        totalDebtBase = DEBT_WETH.balanceOf(user);

        ltv = LTV_BPS;
        currentLiquidationThreshold = LIQUIDATION_THRESHOLD_BPS;

        uint256 maxBorrowBase = (totalCollateralBase * LTV_BPS) / 10_000;
        availableBorrowsBase = maxBorrowBase > totalDebtBase ? maxBorrowBase - totalDebtBase : 0;

        if (totalDebtBase == 0) {
            healthFactor = type(uint256).max;
        } else {
            healthFactor = (totalCollateralBase * LIQUIDATION_THRESHOLD_BPS * 1e18) / (10_000 * totalDebtBase);
        }
    }

    // =================================================================================
    // TEST/DEPLOY HELPERS (not part of the real Aave surface)
    // =================================================================================

    /// @notice Funds this mock with WETH liquidity so it can serve borrows/flash loans in tests.
    function seedLiquidity(uint256 wethAmount) external {
        WETH.safeTransferFrom(msg.sender, address(this), wethAmount);
    }
}
