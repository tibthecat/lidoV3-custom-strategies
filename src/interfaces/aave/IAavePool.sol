// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/**
 * @title IAavePool
 * @notice Minimal surface of Aave v3's IPool needed by AaveStrategy / AaveLeverageStrategy.
 * @dev Deliberately narrow: only the entry points these strategies call. Matches the
 * Aave v3.x Pool ABI (stable across the 3.0/3.1/3.2/3.4 revisions relevant here — unlike
 * ReserveData, these function signatures have not changed).
 */
interface IAavePool {
    /**
     * @notice Supplies an `amount` of underlying asset into the reserve, receiving in return
     * overlying aTokens minted to `onBehalfOf`. Caller must have approved this pool to pull `amount`.
     */
    function supply(address asset, uint256 amount, address onBehalfOf, uint16 referralCode) external;

    /**
     * @notice Withdraws `amount` of underlying asset, burning the equivalent aTokens owned by the caller.
     * @return The final amount withdrawn.
     */
    function withdraw(address asset, uint256 amount, address to) external returns (uint256);

    /**
     * @notice Borrows `amount` of `asset`, provided the caller has enough collateral, or has been
     * granted credit delegation by `onBehalfOf` (via the debt token's approveDelegation) when
     * `onBehalfOf != msg.sender`.
     * @dev interestRateMode: 2 = Variable. (Stable rate mode was removed in Aave v3.2+; this
     * strategy always borrows variable-rate.)
     */
    function borrow(address asset, uint256 amount, uint256 interestRateMode, uint16 referralCode, address onBehalfOf)
        external;

    /**
     * @notice Repays `onBehalfOf`'s debt for `asset`, up to `amount`. Pass type(uint256).max to repay
     * the full outstanding balance. Caller must have approved this pool to pull the repayment.
     * @return The final amount repaid.
     */
    function repay(address asset, uint256 amount, uint256 interestRateMode, address onBehalfOf)
        external
        returns (uint256);

    /**
     * @notice Allows/disallows an already-supplied asset to be used as collateral by the caller.
     */
    function setUserUseReserveAsCollateral(address asset, bool useAsCollateral) external;

    /**
     * @notice Opts the caller into an efficiency-mode category, or out of it with `categoryId == 0`.
     * @dev E-Mode raises LTV and the liquidation threshold for assets inside the category, at the
     * cost of restricting borrowing to that category's assets. wstETH-collateral/WETH-debt looping
     * is only viable inside the ETH-correlated category — outside it the liquidation threshold is
     * far lower and the achievable leverage collapses. Reverts if the resulting position would be
     * unhealthy or holds debt outside the category, so it is set before any debt exists.
     */
    function setUserEMode(uint8 categoryId) external;

    /**
     * @notice The efficiency-mode category `user` is currently opted into; 0 means none.
     */
    function getUserEMode(address user) external view returns (uint256);

    /**
     * @notice Aggregated account data across all reserves, denominated in the pool's base currency
     * (USD, 8 decimals, on mainnet).
     * @return totalCollateralBase Total collateral value.
     * @return totalDebtBase Total debt value.
     * @return availableBorrowsBase Remaining borrow power.
     * @return currentLiquidationThreshold Weighted average liquidation threshold, in bps.
     * @return ltv Weighted average max LTV, in bps.
     * @return healthFactor Health factor, 1e18-scaled. Below 1e18 == eligible for liquidation.
     */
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
        );

    /**
     * @notice Executes a single-asset flash loan against this pool. Aave will call
     * `receiverAddress.executeOperation(asset, amount, premium, msg.sender, params)`
     * before pulling back `amount + premium`; the receiver must approve the pool for that sum
     * inside the callback.
     */
    function flashLoanSimple(
        address receiverAddress,
        address asset,
        uint256 amount,
        bytes calldata params,
        uint16 referralCode
    ) external;

    /// @notice Current flash-loan premium, in bps of the borrowed amount (typically 5 = 0.05%).
    function FLASHLOAN_PREMIUM_TOTAL() external view returns (uint128);
}
