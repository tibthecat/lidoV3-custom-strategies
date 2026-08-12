// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/**
 * @title ISymbioticVault
 * @notice Minimal interface for a Symbiotic **Core V1** collateral vault, restricted to the surface
 *         `SymbioticStrategy` depends on. Pinned to V1 deliberately — see the design note in
 *         `docs/strategy-proposals/05-symbiotic-restaking.md`; V2 vaults have a different surface.
 * @dev A Symbiotic vault is single-collateral: `collateral()` is the only asset it holds, and for our
 *      deployment that asset is wstETH (the strategy asserts `collateral() == WSTETH` at construction).
 *
 *      Epoch model (the reason exits are async):
 *      - The vault runs a monotonic epoch clock; `currentEpoch()` advances every `epochDuration()`
 *        seconds from a fixed genesis. `epochAt(timestamp)` maps any timestamp to its epoch.
 *      - `deposit` credits **active** balance immediately (`activeBalanceOf` goes up).
 *      - `withdraw` moves active balance into a withdrawal bucket keyed by the epoch it was queued
 *        into (the *next* epoch). Those funds leave `activeBalanceOf` at once but are not redeemable
 *        until that epoch has fully elapsed.
 *      - `claim(recipient, epoch)` pays out a matured withdrawal bucket. It is only claimable once
 *        `currentEpoch()` has moved strictly past the bucket's epoch.
 *
 *      Slashing (the reason this strategy's value is non-monotonic): a network can slash pledged
 *      collateral, which reduces `activeBalanceOf` **without** reducing the pool's minted-stETH-share
 *      debt. `activeBalanceOf` is therefore the honest, slashing-aware redeemable value.
 */
interface ISymbioticVault {
    /**
     * @notice The single collateral token managed by this vault.
     * @return The collateral token address (wstETH for our deployment).
     */
    function collateral() external view returns (address);

    /**
     * @notice Deposits `amount` of collateral, crediting active balance to `onBehalfOf`.
     * @dev The caller must have approved the vault for `amount` of `collateral()` beforehand.
     * @param onBehalfOf Account credited with the resulting active shares/stake.
     * @param amount Amount of collateral to deposit.
     * @return depositedAmount Amount of collateral actually pulled in.
     * @return mintedShares Active shares minted for the deposit.
     */
    function deposit(address onBehalfOf, uint256 amount)
        external
        returns (uint256 depositedAmount, uint256 mintedShares);

    /**
     * @notice Queues a withdrawal of `amount`, removing it from the caller's active balance.
     * @dev The withdrawal is bucketed into the next epoch and only becomes claimable via `claim`
     *      once that epoch has elapsed. `claimer` is the account entitled to `claim` the bucket.
     * @param claimer Account entitled to claim the queued withdrawal.
     * @param amount Amount of collateral (by active balance) to withdraw.
     * @return burnedShares Active shares burned from the caller.
     * @return mintedShares Withdrawal shares minted into the epoch bucket.
     */
    function withdraw(address claimer, uint256 amount) external returns (uint256 burnedShares, uint256 mintedShares);

    /**
     * @notice Claims a matured withdrawal bucket for `epoch`, sending the collateral to `recipient`.
     * @dev Reverts (or returns zero, per the concrete vault) if the epoch has not yet elapsed or the
     *      bucket was already claimed.
     * @param recipient Address receiving the claimed collateral.
     * @param epoch Epoch whose withdrawal bucket is being claimed.
     * @return amount Amount of collateral transferred.
     */
    function claim(address recipient, uint256 epoch) external returns (uint256 amount);

    /**
     * @notice Claims several matured withdrawal buckets in one call.
     * @param recipient Address receiving the claimed collateral.
     * @param epochs Epochs whose withdrawal buckets are being claimed.
     * @return amount Total collateral transferred.
     */
    function claimBatch(address recipient, uint256[] calldata epochs) external returns (uint256 amount);

    /**
     * @notice The account's live, slashing-aware redeemable balance.
     * @dev This is what `SymbioticStrategy.wstethOf` surfaces; it can decrease on slashing.
     * @param account Account to query.
     * @return The active balance, denominated in collateral.
     */
    function activeBalanceOf(address account) external view returns (uint256);

    /**
     * @notice Total active shares across all depositors.
     */
    function activeShares() external view returns (uint256);

    /**
     * @notice Total active stake (collateral) across all depositors.
     */
    function activeStake() external view returns (uint256);

    /**
     * @notice The current epoch of the vault's clock.
     */
    function currentEpoch() external view returns (uint256);

    /**
     * @notice The timestamp at which the current epoch began.
     * @dev Together with `currentEpoch()` and `epochDuration()` this pins the epoch clock's genesis,
     *      which is what `SymbioticStrategy.claimableAt` uses to turn a bucket epoch into a wall-clock
     *      time for front-ends.
     * @return The current epoch's start timestamp.
     */
    function currentEpochStart() external view returns (uint256);

    /**
     * @notice The duration of a single epoch, in seconds.
     */
    function epochDuration() external view returns (uint256);

    /**
     * @notice The epoch that a given timestamp falls into.
     * @param timestamp Timestamp to map.
     * @return The epoch index.
     */
    function epochAt(uint48 timestamp) external view returns (uint256);

    /**
     * @notice Whether `account` has already claimed its withdrawal bucket for `epoch`.
     * @param epoch Epoch to query.
     * @param account Account to query.
     * @return True if the bucket was already claimed.
     */
    function isWithdrawalsClaimed(uint256 epoch, address account) external view returns (bool);

    /**
     * @notice The amount `account` has queued for withdrawal in `epoch`.
     * @param epoch Epoch to query.
     * @param account Account to query.
     * @return The queued withdrawal amount, denominated in collateral.
     */
    function withdrawalsOf(uint256 epoch, address account) external view returns (uint256);

    /**
     * @notice The slasher contract wired to this vault (zero if none).
     * @return The slasher address.
     */
    function slasher() external view returns (address);
}
