// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// @dev Morpho Blue market identifier — keccak256(abi.encode(MarketParams)).
type Id is bytes32;

/// @notice The immutable parameters that define a Morpho Blue market. Governance cannot change any
/// field of a live market, so a deployed `(loanToken, collateralToken, oracle, irm, lltv)` tuple is
/// a fixed constant — which is exactly why MorphoLeverageStrategy pins these as immutables.
struct MarketParams {
    address loanToken;
    address collateralToken;
    address oracle;
    address irm;
    uint256 lltv;
}

/// @notice A user's position in a market. `collateral` is a raw balance and does NOT rebase with
/// interest (unlike an Aave aToken); it only moves on supplyCollateral/withdrawCollateral.
struct Position {
    uint256 supplyShares;
    uint128 borrowShares;
    uint128 collateral;
}

/// @notice Aggregate market state. Debt is tracked in shares; convert to assets with
/// totalBorrowAssets / totalBorrowShares (rounding up for what a borrower owes).
struct Market {
    uint128 totalSupplyAssets;
    uint128 totalSupplyShares;
    uint128 totalBorrowAssets;
    uint128 totalBorrowShares;
    uint128 lastUpdate;
    uint128 fee;
}

/**
 * @title IMorpho
 * @notice The subset of the Morpho Blue singleton (`morpho-blue/src/Morpho.sol`) that
 * MorphoLeverageStrategy depends on. Struct returns for `position`/`market` are ABI-compatible with
 * Morpho's auto-generated public-mapping getters (a struct return decodes as the same tuple).
 *
 * @dev Shared-file note: a separate lending-router task also needs this interface for its venue
 * adapter (`supply`/`withdraw`). Those methods are intentionally included here so the two tasks can
 * share one file — extend, do not overwrite.
 */
interface IMorpho {
    // ---- lending (loan token) ----

    function supply(
        MarketParams memory marketParams,
        uint256 assets,
        uint256 shares,
        address onBehalf,
        bytes memory data
    ) external returns (uint256 assetsSupplied, uint256 sharesSupplied);

    function withdraw(
        MarketParams memory marketParams,
        uint256 assets,
        uint256 shares,
        address onBehalf,
        address receiver
    ) external returns (uint256 assetsWithdrawn, uint256 sharesWithdrawn);

    function borrow(
        MarketParams memory marketParams,
        uint256 assets,
        uint256 shares,
        address onBehalf,
        address receiver
    ) external returns (uint256 assetsBorrowed, uint256 sharesBorrowed);

    /// @notice Repays loan-token debt of `onBehalf`. Requires no authorization at all — anyone may
    /// repay for anyone. If `data` is non-empty, `onMorphoRepay(assets, data)` is invoked on
    /// msg.sender AFTER the position's debt is reduced but BEFORE the loan token is pulled from
    /// msg.sender — the hook MorphoLeverageStrategy's unwind relies on.
    function repay(
        MarketParams memory marketParams,
        uint256 assets,
        uint256 shares,
        address onBehalf,
        bytes memory data
    ) external returns (uint256 assetsRepaid, uint256 sharesRepaid);

    // ---- collateral ----

    /// @notice Supplies `assets` of collateral to `onBehalf`. If `data` is non-empty,
    /// `onMorphoSupplyCollateral(assets, data)` is invoked on msg.sender BEFORE the collateral is
    /// pulled from msg.sender — so the callback can borrow against the just-credited position and
    /// use the proceeds to fund the collateral transfer.
    function supplyCollateral(MarketParams memory marketParams, uint256 assets, address onBehalf, bytes memory data)
        external;

    /// @notice Withdraws `assets` of collateral from `onBehalf` to `receiver`. When msg.sender is not
    /// `onBehalf`, requires msg.sender to be an authorized manager of `onBehalf` (see
    /// setAuthorization). Reverts if it would leave `onBehalf` unhealthy.
    function withdrawCollateral(MarketParams memory marketParams, uint256 assets, address onBehalf, address receiver)
        external;

    // ---- flash loans (fee-free) ----

    /// @notice Transfers `assets` of `token` to msg.sender, calls
    /// `onMorphoFlashLoan(assets, data)` on it, then pulls `assets` back — no fee.
    function flashLoan(address token, uint256 assets, bytes calldata data) external;

    // ---- authorization ----

    /// @notice Sets whether `authorized` may manage msg.sender's positions (borrow/withdraw on their
    /// behalf). Covers borrow + withdraw uniformly; repay never needs it.
    function setAuthorization(address authorized, bool newIsAuthorized) external;

    function isAuthorized(address authorizer, address authorized) external view returns (bool);

    // ---- views ----

    function position(Id id, address user) external view returns (Position memory p);

    function market(Id id) external view returns (Market memory m);

    function idToMarketParams(Id id) external view returns (MarketParams memory marketParams);
}
