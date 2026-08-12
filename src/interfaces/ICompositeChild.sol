// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/**
 * @title ICompositeChild
 * @notice The extra view surface `CompositeStrategy` needs from any strategy it composes.
 *
 * @dev Deliberately kept OUT of `IStrategy`. When this repo had three strategies the proposal
 *      suggested extending `IStrategy` directly, but there are now seven `IStrategy` implementers and
 *      forcing these views onto strategies the composite will never touch (GGV, Mellow, the leverage
 *      strategies) only widens the audit surface for no gain. A strategy opts into being composable by
 *      implementing this interface in addition to `IStrategy`; today that is `AaveStrategy` and
 *      `LendingRouterStrategy` (the Milestone 1 synchronous children).
 *
 *      `exitModel()` lets the composite know, per child, whether an exit settles in the same
 *      transaction (`Sync`) or later (`Async`/`Epoch`/`Maturity`). Milestone 1 composes `Sync`
 *      children only; the enum is defined in full so Milestone 2 can add async/epoch children without
 *      an interface change.
 */
interface ICompositeChild {
    /// @notice How an exit request settles.
    /// - `Sync`     : the underlying withdrawal completes inside `requestExitByWsteth`; `finalizeRequestExit`
    ///                is bookkeeping only and the request is claimable immediately (Aave, lending venues).
    /// - `Async`    : settlement happens after an unbounded external delay (e.g. a redeem queue).
    /// - `Epoch`    : settlement is bounded to a protocol epoch boundary (e.g. Symbiotic).
    /// - `Maturity` : settlement is bounded to a fixed maturity date (e.g. a Pendle PT).
    enum ExitModel {
        Sync,
        Async,
        Epoch,
        Maturity
    }

    /// @notice The exit model of this strategy. See {ExitModel}.
    function exitModel() external view returns (ExitModel);

    /// @notice The wstETH a user would receive if they redeemed their entire position right now.
    /// @dev For a `Sync` strategy this equals the currently-held redeemable balance ({wstethOf}).
    function previewRedeemWsteth(address user) external view returns (uint256);

    /// @notice Whether a previously-created exit request is ready to be finalized/claimed.
    /// @dev A finalized or non-existent request returns false. For a `Sync` strategy a live request is
    ///      claimable immediately. The composite polls this before fanning `finalizeRequestExit` out.
    function isClaimable(bytes32 requestId) external view returns (bool);
}
