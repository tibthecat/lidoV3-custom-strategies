// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// @title IMorphoOracle
/// @notice A Morpho Blue market oracle. `price()` returns the collateral price quoted in loan-token
/// terms, scaled by `1e36` (Morpho's ORACLE_PRICE_SCALE, adjusted for token decimals).
/// @dev Read ONLY by MorphoLeverageStrategy.healthFactorOf, a UI-only, non-authoritative view. The
/// authoritative on-chain gates are caller-supplied raw-amount post-conditions, never this feed.
interface IMorphoOracle {
    function price() external view returns (uint256);
}
