// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/**
 * @title ISymbioticSlasher
 * @notice Views-only interface for a Symbiotic **Core V1** slasher, used purely for risk disclosure.
 * @dev The strategy never *calls* the slasher — slashing is initiated by networks, not by us. This
 *      interface exists so `SymbioticStrategy.maxSlashableOf` and off-chain risk tooling can read the
 *      slasher's type and wiring.
 *
 *      On worst-case exposure: in V1 a network can, in the limit, slash the entire pledged active
 *      balance. The honest worst case for a position is therefore its full `activeBalanceOf` — there
 *      is no per-account cap the slasher exposes that would make it smaller. `maxSlashableOf` reflects
 *      that rather than reading a (non-existent) tighter bound from here.
 */
interface ISymbioticSlasher {
    /**
     * @notice The vault this slasher is wired to.
     * @return The vault address.
     */
    function vault() external view returns (address);

    /**
     * @notice The slasher variant (e.g. instant slasher vs. veto slasher), as a numeric tag.
     * @dev Kept as a raw uint so this interface stays valid across V1 slasher variants without
     *      pulling in their differing enums.
     * @return The slasher type tag.
     */
    function TYPE() external view returns (uint64);

    /**
     * @notice Cumulative amount slashed for `subnetwork`/`operator` up to `captureTimestamp`.
     * @dev Present for disclosure/analytics; monotonically non-decreasing.
     * @param subnetwork The subnetwork identifier.
     * @param operator The operator being queried.
     * @param captureTimestamp The timestamp up to which to sum slashes.
     * @return The cumulative slashed amount.
     */
    function cumulativeSlash(bytes32 subnetwork, address operator, uint48 captureTimestamp)
        external
        view
        returns (uint256);
}
