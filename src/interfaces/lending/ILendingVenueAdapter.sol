// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// @notice A single call the caller's StrategyCallForwarder should execute, encoded as a
/// `(target, data)` pair. Adapters return arrays of these rather than executing anything
/// themselves — see ILendingVenueAdapter for why.
struct Call {
    address target;
    bytes data;
}

/**
 * @title ILendingVenueAdapter
 * @notice Venue-agnostic view over a single wstETH lending venue (Aave v3, Morpho Blue, ...),
 *         used by LendingRouterStrategy to supply/withdraw wstETH without hard-coding any one
 *         protocol.
 *
 * @dev Design decision (adapters return calldata, they do not execute) — an adapter is a
 *      stateless, immutable, unprivileged contract. Its `supplyCalls`/`withdrawCalls` are *view*
 *      functions returning `Call[]` arrays that the user's per-account StrategyCallForwarder then
 *      executes via `doCall`. This mirrors how AaveStrategy already composes `fwd.doCall`
 *      sequences, and keeps two invariants intact:
 *        1. custody never leaves the forwarder — the venue position (aTokens, Morpho collateral,
 *           supply shares) is credited to and held by the forwarder, never the adapter or strategy;
 *        2. adapters hold no roles and touch no funds, so a buggy or malicious adapter can at worst
 *           return calldata that reverts or loses value in the forwarder — it can never move funds
 *           on its own. The router's rebalance post-condition (total wstETH did not fall beyond a
 *           tolerance) is the backstop against a value-losing adapter.
 *
 *      Every adapter must be wstETH-in / wstETH-out: `asset()` must equal the pool's wstETH, because
 *      the pool's minted-stETH-share debt can only be repaid with real wstETH at the forwarder
 *      (see LendingRouterStrategy.burnWsteth). The router enforces `asset() == WSTETH` in addVenue.
 */
interface ILendingVenueAdapter {
    /// @notice The underlying asset supplied to this venue. Must equal the pool's WSTETH.
    function asset() external view returns (address);

    /// @notice The token evidencing the position (e.g. aWSTETH). May be `address(0)` for venues
    ///         whose position is internal accounting rather than an ERC20 (e.g. Morpho Blue).
    function positionToken() external view returns (address);

    /// @notice Calldata that supplies `amount` of `asset()` from `holder` into the venue, crediting
    ///         the resulting position to `holder`. Assumes `holder` already holds `amount` wstETH.
    function supplyCalls(uint256 amount, address holder) external view returns (Call[] memory);

    /// @notice Calldata that withdraws `amount` of `asset()` from the venue back to raw wstETH held
    ///         by `holder`.
    function withdrawCalls(uint256 amount, address holder) external view returns (Call[] memory);

    /// @notice The live wstETH-denominated balance `holder` holds in this venue. Reads a live
    ///         balance (not a mint-time snapshot) so accrued yield is reflected.
    function balanceOf(address holder) external view returns (uint256 wsteth);
}
