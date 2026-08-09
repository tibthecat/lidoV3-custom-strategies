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
    error HealthFactorTooLow(address user, uint256 healthFactor);
    error BorrowExceedsLtv(address user, uint256 debtBase, uint256 maxBorrowBase);
    error UnknownEModeCategory(uint8 categoryId);

    uint256 public constant VARIABLE_RATE_MODE = 2;

    /// @dev bps, approximating wstETH/WETH's real Aave mainnet risk params at time of writing.
    uint256 public constant LTV_BPS = 7850;
    uint256 public constant LIQUIDATION_THRESHOLD_BPS = 8250;

    /// @dev The single efficiency-mode category this mock knows about, standing in for a real
    /// market's ETH-correlated category. The gap between these and the default numbers above is
    /// the whole point of E-Mode: the same health-factor floor permits substantially more leverage
    /// inside the category, which is why wstETH/WETH looping is only viable there.
    uint8 public constant E_MODE_CATEGORY_ID = 1;
    uint256 public constant E_MODE_LTV_BPS = 9300;
    uint256 public constant E_MODE_LIQUIDATION_THRESHOLD_BPS = 9500;

    /// @dev Notional wstETH -> WETH price, 1e27 fixed point (Aave "ray"). ~1.15 approximates
    /// wstETH's stETH-accrual premium over ETH at time of writing; a real deployment reads this
    /// from Aave's oracle instead, which will drift over time as stETH accrues rewards.
    /// @dev Deliberately mutable (see setWstethPriceInWethRay) rather than constant, so tests can
    /// move it. Two things need that: exercising the strategy's MIN_HEALTH_FACTOR_WAD floor under a
    /// falling price, and driving this pool's price *away* from MockSwapAdapter's — which is what
    /// an oracle misconfiguration looks like from the strategy's point of view.
    uint256 public WSTETH_PRICE_IN_WETH_RAY = 1.15e27;

    uint16 public constant FLASHLOAN_PREMIUM_TOTAL = 5; // 0.05%, matches Aave v3 mainnet default

    IERC20 public immutable WSTETH;
    IERC20 public immutable WETH;
    MockAToken public immutable A_WSTETH;
    MockVariableDebtToken public immutable DEBT_WETH;

    mapping(address user => uint256 categoryId) internal _userEMode;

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

    /// @dev Real Aave runs ValidationLogic.validateHFAndLtv after the burn, so a withdrawal that
    /// would leave the caller undercollateralized reverts. Without that check here, a mock lets a
    /// leveraged account walk its own collateral out from under live debt.
    function withdraw(address asset, uint256 amount, address to) external returns (uint256) {
        if (asset != address(WSTETH)) revert UnsupportedAsset(asset);
        A_WSTETH.burn(msg.sender, amount);
        _checkHealthFactor(msg.sender);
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
        // Real Aave gates borrowing on LTV (a stricter bar than the liquidation threshold) via
        // ValidationLogic.validateBorrow, so an over-leveraged build fails here rather than only at
        // the strategy's own post-hoc health-factor check.
        _checkBorrowWithinLtv(onBehalfOf);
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
    // E-MODE
    // =================================================================================

    /// @dev Real Aave also rejects a switch that would leave the caller unhealthy or strand debt
    /// outside the category. Only the leaving-unhealthy case is modelled here, since this mock has
    /// a single borrowable reserve and it belongs to the category.
    function setUserEMode(uint8 categoryId) external {
        if (categoryId != 0 && categoryId != E_MODE_CATEGORY_ID) revert UnknownEModeCategory(categoryId);

        _userEMode[msg.sender] = categoryId;
        _checkHealthFactor(msg.sender);
    }

    function getUserEMode(address user) external view returns (uint256) {
        return _userEMode[user];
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
        totalCollateralBase = _collateralBase(user);
        totalDebtBase = DEBT_WETH.balanceOf(user);

        ltv = _ltvBps(user);
        currentLiquidationThreshold = _liquidationThresholdBps(user);

        uint256 maxBorrowBase = (totalCollateralBase * ltv) / 10_000;
        availableBorrowsBase = maxBorrowBase > totalDebtBase ? maxBorrowBase - totalDebtBase : 0;

        healthFactor = _healthFactor(user);
    }

    /**
     * @notice Health-factor gate that MockAToken calls on every account-to-account aToken transfer.
     * @dev Mirrors real Aave's Pool.finalizeTransfer -> ValidationLogic.validateHFAndLtv. This is
     *      what makes "pull the collateral out before repaying the debt" fail in tests instead of
     *      only on mainnet.
     */
    function finalizeTransfer(address from) external view {
        _checkHealthFactor(from);
    }

    // =================================================================================
    // RISK CHECKS
    // =================================================================================

    function _collateralBase(address user) internal view returns (uint256) {
        return (A_WSTETH.balanceOf(user) * WSTETH_PRICE_IN_WETH_RAY) / 1e27;
    }

    /// @dev Risk parameters depend on whether the user is opted into E-Mode, which is the entire
    /// reason the strategy bothers calling setUserEMode.
    function _ltvBps(address user) internal view returns (uint256) {
        return _userEMode[user] == E_MODE_CATEGORY_ID ? E_MODE_LTV_BPS : LTV_BPS;
    }

    function _liquidationThresholdBps(address user) internal view returns (uint256) {
        return _userEMode[user] == E_MODE_CATEGORY_ID ? E_MODE_LIQUIDATION_THRESHOLD_BPS : LIQUIDATION_THRESHOLD_BPS;
    }

    /// @dev 1e18-scaled, type(uint256).max when the user has no debt — same convention as Aave.
    function _healthFactor(address user) internal view returns (uint256) {
        uint256 debtBase = DEBT_WETH.balanceOf(user);
        if (debtBase == 0) return type(uint256).max;

        return (_collateralBase(user) * _liquidationThresholdBps(user) * 1e18) / (10_000 * debtBase);
    }

    /// @dev Applied after anything that reduces a user's collateral (withdraw, aToken transfer).
    /// Aave's own liquidation floor is a health factor of exactly 1e18; the *strategy's*
    /// MIN_HEALTH_FACTOR_WAD is a separate, stricter bar checked by the strategy itself.
    function _checkHealthFactor(address user) internal view {
        uint256 healthFactor = _healthFactor(user);
        if (healthFactor < 1e18) revert HealthFactorTooLow(user, healthFactor);
    }

    /// @dev Applied after borrowing. Note this uses LTV, not the liquidation threshold — Aave lets
    /// you hold a position down to LT but only lets you *open* debt up to LTV.
    function _checkBorrowWithinLtv(address user) internal view {
        uint256 debtBase = DEBT_WETH.balanceOf(user);
        if (debtBase == 0) return;

        uint256 maxBorrowBase = (_collateralBase(user) * _ltvBps(user)) / 10_000;
        if (debtBase > maxBorrowBase) revert BorrowExceedsLtv(user, debtBase, maxBorrowBase);
    }

    // =================================================================================
    // TEST/DEPLOY HELPERS (not part of the real Aave surface)
    // =================================================================================

    /// @notice Moves the notional oracle price. Not part of the real Aave surface.
    /// @dev Lets tests simulate a falling wstETH/ETH rate (to exercise health-factor floors and
    ///      liquidation proximity) and, by moving this without moving MockSwapAdapter's rate, an
    ///      oracle/market divergence — the shape of the March 2026 CAPO misconfiguration.
    /// @param priceRay New wstETH price denominated in WETH, 1e27 fixed point.
    function setWstethPriceInWethRay(uint256 priceRay) external {
        WSTETH_PRICE_IN_WETH_RAY = priceRay;
    }

    /// @notice Funds this mock with WETH liquidity so it can serve borrows/flash loans in tests.
    function seedLiquidity(uint256 wethAmount) external {
        WETH.safeTransferFrom(msg.sender, address(this), wethAmount);
    }
}
