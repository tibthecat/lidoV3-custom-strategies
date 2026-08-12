// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {ISymbioticVault} from "src/interfaces/symbiotic/ISymbioticVault.sol";

/**
 * @title MockSymbioticVault
 * @notice Minimal Symbiotic Core V1 collateral-vault stand-in for `SymbioticStrategy` unit tests.
 * @dev Faithful to the mechanics the strategy depends on, and no more:
 *      - single collateral token, custodied 1:1 (no share price drift): `activeBalanceOf` is denominated
 *        directly in collateral and shares track stake 1:1;
 *      - a real timestamp-driven epoch clock — `currentEpoch()` advances every `EPOCH_DURATION` seconds
 *        from the genesis captured at construction, so tests advance epochs with `vm.warp`, not a setter;
 *      - `withdraw` moves active balance into the *next* epoch's bucket (`currentEpoch() + 1`), and
 *        `claim(recipient, epoch)` only pays out once `currentEpoch()` has moved strictly past that epoch —
 *        this is the async, epoch-bounded exit the strategy's `finalizeRequestExit` gates on;
 *      - a `slash(account, amount)` test hook reduces an account's active balance and removes the
 *        corresponding collateral from the vault (sent to a burn sink), simulating principal loss.
 *        Slashing is the entire risk story for this strategy — the hook exists so a test can assert that
 *        after a slash `activeBalanceOf` drops and a later `claim` pays out less than was minted against.
 *
 *      Seed nothing: the vault only ever holds collateral that was deposited into it.
 */
contract MockSymbioticVault is ISymbioticVault {
    /// @dev Where slashed collateral is sent so it can never back a later claim.
    address internal constant BURN_SINK = address(0xdead);

    address public immutable COLLATERAL;
    uint256 public immutable EPOCH_DURATION;
    /// @dev Timestamp the epoch clock is measured from; epoch 0 spans [GENESIS, GENESIS + EPOCH_DURATION).
    uint256 public immutable GENESIS;

    address public slasher;

    uint256 public activeShares;
    uint256 public activeStake;

    mapping(address account => uint256) internal _activeBalance;
    mapping(uint256 epoch => mapping(address account => uint256)) internal _withdrawals;
    mapping(uint256 epoch => mapping(address account => bool)) internal _claimed;

    error ZeroCollateral();
    error InsufficientActiveBalance();
    error NotYetClaimable();
    error AlreadyClaimed();
    error TransferFailed();

    /**
     * @param collateral_ The single collateral token (wstETH in the real deployment).
     * @param epochDuration_ Epoch length in seconds.
     */
    constructor(address collateral_, uint256 epochDuration_) {
        if (collateral_ == address(0)) revert ZeroCollateral();
        COLLATERAL = collateral_;
        EPOCH_DURATION = epochDuration_;
        GENESIS = block.timestamp;
    }

    // ================================================================================
    // ISymbioticVault
    // ================================================================================

    /// @inheritdoc ISymbioticVault
    function collateral() external view returns (address) {
        return COLLATERAL;
    }

    /// @inheritdoc ISymbioticVault
    function deposit(address onBehalfOf, uint256 amount)
        external
        returns (uint256 depositedAmount, uint256 mintedShares)
    {
        _pull(msg.sender, amount);
        _activeBalance[onBehalfOf] += amount;
        activeStake += amount;
        activeShares += amount; // 1:1 in this mock
        return (amount, amount);
    }

    /// @inheritdoc ISymbioticVault
    function withdraw(address claimer, uint256 amount) external returns (uint256 burnedShares, uint256 mintedShares) {
        if (amount > _activeBalance[msg.sender]) revert InsufficientActiveBalance();
        _activeBalance[msg.sender] -= amount;
        activeStake -= amount;
        activeShares -= amount;

        uint256 epoch = currentEpoch() + 1;
        _withdrawals[epoch][claimer] += amount;
        return (amount, amount);
    }

    /// @inheritdoc ISymbioticVault
    function claim(address recipient, uint256 epoch) public returns (uint256 amount) {
        if (currentEpoch() <= epoch) revert NotYetClaimable();
        if (_claimed[epoch][msg.sender]) revert AlreadyClaimed();

        amount = _withdrawals[epoch][msg.sender];
        _claimed[epoch][msg.sender] = true;
        if (amount != 0) {
            _push(recipient, amount);
        }
    }

    /// @inheritdoc ISymbioticVault
    function claimBatch(address recipient, uint256[] calldata epochs) external returns (uint256 amount) {
        for (uint256 i = 0; i < epochs.length; ++i) {
            amount += claim(recipient, epochs[i]);
        }
    }

    /// @inheritdoc ISymbioticVault
    function activeBalanceOf(address account) external view returns (uint256) {
        return _activeBalance[account];
    }

    /// @inheritdoc ISymbioticVault
    function currentEpoch() public view returns (uint256) {
        return (block.timestamp - GENESIS) / EPOCH_DURATION;
    }

    /// @inheritdoc ISymbioticVault
    function currentEpochStart() external view returns (uint256) {
        return GENESIS + currentEpoch() * EPOCH_DURATION;
    }

    /// @inheritdoc ISymbioticVault
    function epochDuration() external view returns (uint256) {
        return EPOCH_DURATION;
    }

    /// @inheritdoc ISymbioticVault
    function epochAt(uint48 timestamp) external view returns (uint256) {
        return (uint256(timestamp) - GENESIS) / EPOCH_DURATION;
    }

    /// @inheritdoc ISymbioticVault
    function isWithdrawalsClaimed(uint256 epoch, address account) external view returns (bool) {
        return _claimed[epoch][account];
    }

    /// @inheritdoc ISymbioticVault
    function withdrawalsOf(uint256 epoch, address account) external view returns (uint256) {
        return _withdrawals[epoch][account];
    }

    // ================================================================================
    // TEST HOOKS
    // ================================================================================

    /**
     * @notice Test hook: slash `amount` of `account`'s active balance, destroying that collateral.
     * @dev Caps at the account's active balance. The slashed collateral leaves the vault so it can
     *      never fund a later claim, mirroring real principal loss. Does not touch already-queued
     *      withdrawals — tests target slashing of a live (active) position.
     * @param account Account whose active position is slashed.
     * @param amount Amount to slash (clamped to the active balance).
     */
    function slash(address account, uint256 amount) external {
        uint256 bal = _activeBalance[account];
        if (amount > bal) amount = bal;
        _activeBalance[account] = bal - amount;
        activeStake -= amount;
        activeShares -= amount;
        if (amount != 0) {
            _push(BURN_SINK, amount);
        }
    }

    /**
     * @notice Test hook: slash `amount` from an already-queued withdrawal bucket, destroying that
     *         collateral so the later claim settles short.
     * @dev Real Symbiotic slashing can reach collateral that is mid-withdrawal, not only active stake.
     *      This hook exists to drive the shortfall path in `finalizeRequestExit`: it reduces the
     *      claimable bucket and removes the backing so the claim pays out less than was requested.
     * @param account Account whose queued withdrawal is slashed.
     * @param epoch Epoch bucket to slash.
     * @param amount Amount to slash (clamped to the bucket).
     */
    function slashWithdrawal(address account, uint256 epoch, uint256 amount) external {
        uint256 queued = _withdrawals[epoch][account];
        if (amount > queued) amount = queued;
        _withdrawals[epoch][account] = queued - amount;
        if (amount != 0) {
            _push(BURN_SINK, amount);
        }
    }

    /**
     * @notice Test hook: wire a slasher address for `slasher()` disclosure reads.
     * @param slasher_ The slasher address to report.
     */
    function setSlasher(address slasher_) external {
        slasher = slasher_;
    }

    // ================================================================================
    // INTERNAL
    // ================================================================================

    function _pull(address from, uint256 amount) internal {
        if (amount == 0) return;
        if (!IERC20(COLLATERAL).transferFrom(from, address(this), amount)) revert TransferFailed();
    }

    function _push(address to, uint256 amount) internal {
        if (amount == 0) return;
        if (!IERC20(COLLATERAL).transfer(to, amount)) revert TransferFailed();
    }
}
