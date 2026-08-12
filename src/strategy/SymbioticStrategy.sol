// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {AllowList} from "src/AllowList.sol";
import {StvStETHPool} from "src/StvStETHPool.sol";
import {WithdrawalQueue} from "src/WithdrawalQueue.sol";

import {ICompositeChild} from "src/interfaces/ICompositeChild.sol";
import {IStrategy} from "src/interfaces/IStrategy.sol";
import {IStrategyCallForwarder} from "src/interfaces/IStrategyCallForwarder.sol";
import {IWstETH} from "src/interfaces/core/IWstETH.sol";
import {ISymbioticVault} from "src/interfaces/symbiotic/ISymbioticVault.sol";

import {StrategyCallForwarderRegistry} from "src/strategy/StrategyCallForwarderRegistry.sol";
import {FeaturePausable} from "src/utils/FeaturePausable.sol";

/**
 * @title SymbioticStrategy
 * @notice Strategy adapter that deposits a user's minted wstETH into a Symbiotic **Core V1** collateral
 *         vault, where it earns a collateral premium for backing networks, and unwinds it through the
 *         vault's epoch-bounded withdraw/claim flow.
 * @dev Uses a per-user StrategyCallForwarder to custody the position and act on the user's behalf,
 *      identical to the other strategies. Design shape mirrors {MellowStrategy} (async, SUPPLY/exit
 *      feature split) rather than {AaveStrategy} (synchronous), because the Symbiotic exit is genuinely
 *      asynchronous: `withdraw` queues collateral into a future epoch and `claim` only pays out once
 *      that epoch has elapsed.
 *
 *      Two properties make this strategy different from every other one in the repo, and both are
 *      deliberate — see docs/strategy-proposals/05-symbiotic-restaking.md:
 *
 *      1. `wstethOf` is **non-monotonic**. It returns the vault's live `activeBalanceOf`, which a
 *         network can reduce by slashing. This is the honest redeemable value: slashing destroys
 *         principal while leaving the pool's minted-stETH-share debt untouched, and reading the live
 *         balance is what makes that shortfall observable. Do not "fix" this to a cached/monotonic
 *         value to match {MellowStrategy.wstethOf} — the two intentionally differ (Mellow returns loose
 *         forwarder wstETH; here we return the in-vault position).
 *
 *      2. Exits are **epoch-bounded and fail-until-ready**. `requestExitByWsteth` queues a withdrawal
 *         and records the bucket epoch; `finalizeRequestExit` reverts {NotYetClaimable} until the
 *         vault's clock has moved past that epoch. `isClaimable`/`claimableAt` let front-ends avoid
 *         submitting doomed finalize transactions.
 *
 * Access control:
 * - DEFAULT_ADMIN_ROLE: manages roles.
 * - SUPPLY_PAUSE_ROLE / SUPPLY_RESUME_ROLE: control the supply feature.
 * - WITHDRAW_PAUSE_ROLE / WITHDRAW_RESUME_ROLE: control the exit-request feature.
 */
contract SymbioticStrategy is IStrategy, ICompositeChild, AllowList, FeaturePausable, StrategyCallForwarderRegistry {
    // ================================================================================
    // CONSTANTS / ROLES
    // ================================================================================

    /// @notice Feature flag id used by FeaturePausable to gate supply operations.
    bytes32 public constant SUPPLY_FEATURE = keccak256("SUPPLY_FEATURE");
    /// @notice Role that can pause supply operations.
    bytes32 public constant SUPPLY_PAUSE_ROLE = keccak256("SUPPLY_PAUSE_ROLE");
    /// @notice Role that can resume supply operations.
    bytes32 public constant SUPPLY_RESUME_ROLE = keccak256("SUPPLY_RESUME_ROLE");

    /// @notice Feature flag id used by FeaturePausable to gate exit-request operations.
    bytes32 public constant WITHDRAW_FEATURE = keccak256("WITHDRAW_FEATURE");
    /// @notice Role that can pause exit-request operations.
    bytes32 public constant WITHDRAW_PAUSE_ROLE = keccak256("WITHDRAW_PAUSE_ROLE");
    /// @notice Role that can resume exit-request operations.
    bytes32 public constant WITHDRAW_RESUME_ROLE = keccak256("WITHDRAW_RESUME_ROLE");

    // ================================================================================
    // IMMUTABLES
    // ================================================================================

    address public immutable POOL;
    IWstETH public immutable WSTETH;
    ISymbioticVault public immutable SYMBIOTIC_VAULT;

    // ================================================================================
    // STORAGE
    // ================================================================================

    /**
     * @param user Original user who initiated the exit (owner of the request).
     * @param wsteth Amount of wstETH the withdrawal was queued for (pre-settlement; the claimed
     *        amount may be smaller if the position is slashed before withdraw).
     * @param epoch Symbiotic vault epoch the withdrawal was bucketed into. Claimable once the vault's
     *        `currentEpoch()` has moved strictly past this value.
     * @param finalized Whether `finalizeRequestExit` has already settled this request.
     */
    struct ExitRequest {
        address user;
        uint256 wsteth;
        uint256 epoch;
        bool finalized;
    }

    mapping(bytes32 requestId => ExitRequest) internal _exitRequests;

    // ================================================================================
    // EVENTS
    // ================================================================================

    /**
     * @notice Emitted after wstETH is deposited into the Symbiotic vault for a user.
     * @param recipient User who initiated the supply.
     * @param referralAddress Referral address passed through.
     * @param wstethAmount Amount of wstETH deposited into the vault.
     */
    event SymbioticDeposited(address indexed recipient, address indexed referralAddress, uint256 wstethAmount);

    /**
     * @notice Emitted when a claim settles fewer assets than the request was queued for.
     * @dev Signals realized slashing (or rounding) between request and settlement; the difference is
     *      a principal loss the user cannot repay from strategy proceeds.
     * @param user User whose exit settled short.
     * @param requestId The exit request id.
     * @param requested Amount the withdrawal was queued for.
     * @param claimed Amount actually received on claim.
     */
    event SymbioticExitShortfall(address indexed user, bytes32 requestId, uint256 requested, uint256 claimed);

    // ================================================================================
    // ERRORS
    // ================================================================================

    error ZeroArgument(string name);
    error CollateralMismatch();
    error SupplyFailed();
    error ExitPaused();
    error ExitRequestNotFound();
    error NotRequestOwner();
    error ExitAlreadyFinalized();
    error NotYetClaimable();

    // ================================================================================
    // CONSTRUCTOR / INITIALIZER
    // ================================================================================

    /**
     * @param strategyId_ Strategy id used by StrategyCallForwarderRegistry.
     * @param strategyCallForwarderImpl_ Implementation address for user call-forwarders.
     * @param pool_ StvStETHPool used for minting wstETH / tracking stv shares.
     * @param symbioticVault_ Symbiotic V1 collateral vault this strategy integrates with.
     * @param allowListEnabled_ Whether the allow-list is active.
     */
    constructor(
        bytes32 strategyId_,
        address strategyCallForwarderImpl_,
        address pool_,
        ISymbioticVault symbioticVault_,
        bool allowListEnabled_
    ) StrategyCallForwarderRegistry(strategyId_, strategyCallForwarderImpl_) AllowList(allowListEnabled_) {
        if (pool_ == address(0)) revert ZeroArgument("pool");
        if (address(symbioticVault_) == address(0)) revert ZeroArgument("symbioticVault");

        address wsteth = address(StvStETHPool(payable(pool_)).WSTETH());
        // Cheap, and catches a catastrophic misconfiguration (wrong-collateral vault) at deploy time:
        // the vault must custody exactly the token we mint and burn against the pool.
        if (symbioticVault_.collateral() != wsteth) revert CollateralMismatch();

        POOL = pool_;
        WSTETH = IWstETH(wsteth);
        SYMBIOTIC_VAULT = symbioticVault_;

        _pauseFeature(SUPPLY_FEATURE);

        _disableInitializers();
    }

    /**
     * @notice Initializes roles and AccessControl state. Called once by Factory.sol via proxy.
     * @param admin_ Address receiving DEFAULT_ADMIN_ROLE (the pool's timelock).
     * @param supplyPauser_ Optional address receiving SUPPLY_PAUSE_ROLE (0x0 if none).
     */
    function initialize(address admin_, address supplyPauser_) external initializer {
        if (admin_ == address(0)) revert ZeroArgument("_admin");

        _grantRole(DEFAULT_ADMIN_ROLE, admin_);
        if (address(0) != supplyPauser_) {
            _grantRole(SUPPLY_PAUSE_ROLE, supplyPauser_);
        }

        _initializeAllowList(admin_);
        __AccessControlEnumerable_init();
    }

    // ================================================================================
    // PAUSE / RESUME
    // ================================================================================

    /// @notice Pause supply operations (previewSupply will return false; supply will revert).
    function pauseSupply() external onlyRole(SUPPLY_PAUSE_ROLE) {
        _pauseFeature(SUPPLY_FEATURE);
    }

    /// @notice Resume supply operations.
    function resumeSupply() external onlyRole(SUPPLY_RESUME_ROLE) {
        _resumeFeature(SUPPLY_FEATURE);
    }

    /// @notice Pause exit-request operations (requestExitByWsteth will revert).
    /// @dev Deliberately does not block finalizeRequestExit — a user with an already-queued withdrawal
    ///      must always be able to claim it once its epoch elapses.
    function pauseExit() external onlyRole(WITHDRAW_PAUSE_ROLE) {
        _pauseFeature(WITHDRAW_FEATURE);
    }

    /// @notice Resume exit-request operations.
    function resumeExit() external onlyRole(WITHDRAW_RESUME_ROLE) {
        _resumeFeature(WITHDRAW_FEATURE);
    }

    // ================================================================================
    // SUPPLY
    // ================================================================================

    /**
     * @notice Preview whether a supply call would currently succeed.
     * @dev No share-price math (unlike Mellow) — a Symbiotic deposit is a 1:1 wstETH-in flow, so this
     *      only checks pause + allowlist state.
     */
    function previewSupply(address msgSender) public view returns (bool success) {
        if (isFeaturePaused(SUPPLY_FEATURE)) return false;
        if (ALLOW_LIST_ENABLED && !isAllowListed(msgSender)) return false;
        return true;
    }

    /**
     * @notice Supplies assets to the strategy and deposits the minted wstETH into the Symbiotic vault.
     * @dev Workflow: optional ETH -> stv in the pool; mint wstETH in the pool; approve and deposit the
     *      wstETH into the Symbiotic vault, crediting active balance to the user's forwarder.
     * @param referral Referral address forwarded through to the supply event.
     * @param wstethToMint Amount of wstETH to mint in the pool and deposit into the vault.
     * @param params Opaque data forwarded to the StrategySupplied event (unused by V1).
     * @return stv Amount of stv minted if ETH was supplied (0 if msg.value == 0).
     */
    function supply(address referral, uint256 wstethToMint, bytes calldata params)
        external
        payable
        returns (uint256 stv)
    {
        if (msg.value == 0 && wstethToMint == 0) {
            revert ZeroArgument("msg.value and wstethToMint");
        }

        address user = _msgSender();
        if (!previewSupply(user)) revert SupplyFailed();

        IStrategyCallForwarder fwd = _getOrCreateCallForwarder(user);

        if (msg.value > 0) {
            stv = StvStETHPool(payable(POOL)).depositETH{value: msg.value}(address(fwd), referral);
        }

        if (wstethToMint > 0) {
            fwd.doCall(POOL, abi.encodeWithSelector(StvStETHPool.mintWsteth.selector, wstethToMint));
            fwd.doCall(
                address(WSTETH), abi.encodeWithSelector(WSTETH.approve.selector, address(SYMBIOTIC_VAULT), wstethToMint)
            );
            fwd.doCall(address(SYMBIOTIC_VAULT), abi.encodeCall(ISymbioticVault.deposit, (address(fwd), wstethToMint)));

            emit SymbioticDeposited(user, referral, wstethToMint);
        }

        emit StrategySupplied(user, referral, msg.value, stv, wstethToMint, params);
    }

    // ================================================================================
    // EXIT PATH
    // ================================================================================

    /**
     * @notice Queues a withdrawal of `_wsteth` from the Symbiotic vault into the next epoch's bucket.
     * @dev The withdrawal leaves `activeBalanceOf` immediately but is not claimable until its epoch has
     *      elapsed; `finalizeRequestExit` performs the actual claim. The vault caps `_wsteth` at the
     *      forwarder's current active balance, so a slashed position cannot queue more than it holds.
     *
     *      The requestId is keyed by `(user, epoch)`, not by a unique nonce, because the vault merges
     *      every withdrawal a forwarder makes in the same epoch into a single claimable bucket. Keying
     *      per-nonce would mint distinct ids that all point at that one bucket, so the first finalize
     *      would drain it and every other id would be permanently stuck. Instead, repeated exits within
     *      one epoch accumulate onto the same request and settle with a single finalize — mirroring
     *      {MellowStrategy}, whose ids are keyed by timestamp for the same reason.
     * @param _wsteth Amount of wstETH (by active balance) to withdraw.
     * @param _params Opaque data forwarded to the StrategyExitRequested event.
     * @return requestId The Strategy request id, to be passed to finalizeRequestExit.
     */
    function requestExitByWsteth(uint256 _wsteth, bytes calldata _params) external returns (bytes32 requestId) {
        if (_wsteth == 0) revert ZeroArgument("_wsteth");
        if (isFeaturePaused(WITHDRAW_FEATURE)) revert ExitPaused();

        address user = _msgSender();
        IStrategyCallForwarder fwd = _getOrCreateCallForwarder(user);

        // The vault buckets the withdrawal into currentEpoch() + 1; record the same value so
        // finalize can gate on it. currentEpoch() is constant within the transaction.
        uint256 epoch = SYMBIOTIC_VAULT.currentEpoch() + 1;
        fwd.doCall(address(SYMBIOTIC_VAULT), abi.encodeCall(ISymbioticVault.withdraw, (address(fwd), _wsteth)));

        requestId = keccak256(abi.encode(user, epoch));
        ExitRequest storage request = _exitRequests[requestId];
        if (request.user == address(0)) {
            _exitRequests[requestId] = ExitRequest({user: user, wsteth: _wsteth, epoch: epoch, finalized: false});
        } else {
            // Same-epoch top-up: the vault has merged this into the existing bucket, so accumulate onto
            // the existing request rather than creating a second id for the same bucket. A prior finalize
            // is impossible here — the request only becomes finalizable once the vault has moved past
            // `epoch`, at which point a new exit would compute a strictly larger epoch and a fresh id.
            request.wsteth += _wsteth;
        }

        emit StrategyExitRequested(user, requestId, _wsteth, _params);
    }

    /**
     * @notice Finalizes a previously requested exit by claiming the matured withdrawal bucket into the
     *         caller's forwarder as raw wstETH.
     * @dev Fail-until-ready: reverts {NotYetClaimable} while the vault's clock has not moved past the
     *      request's epoch. The claimed amount can be smaller than the requested amount if the position
     *      was slashed before withdraw — {SymbioticExitShortfall} is emitted in that case, and the
     *      shortfall is a principal loss the user cannot repay from strategy proceeds.
     * @param requestId The Strategy request id returned by requestExitByWsteth.
     */
    function finalizeRequestExit(bytes32 requestId) external {
        ExitRequest storage request = _exitRequests[requestId];
        if (request.user == address(0)) revert ExitRequestNotFound();
        if (request.user != _msgSender()) revert NotRequestOwner();
        if (request.finalized) revert ExitAlreadyFinalized();
        if (SYMBIOTIC_VAULT.currentEpoch() <= request.epoch) revert NotYetClaimable();

        request.finalized = true;

        IStrategyCallForwarder fwd = _getOrCreateCallForwarder(request.user);
        bytes memory result =
            fwd.doCall(address(SYMBIOTIC_VAULT), abi.encodeCall(ISymbioticVault.claim, (address(fwd), request.epoch)));
        uint256 claimed = abi.decode(result, (uint256));

        if (claimed < request.wsteth) {
            emit SymbioticExitShortfall(request.user, requestId, request.wsteth, claimed);
        }

        emit StrategyExitFinalized(request.user, requestId, claimed);
    }

    /**
     * @notice Burns wstETH held at the caller's forwarder to reduce the pool-level minted-stETH-share
     *         debt. Expects the forwarder to already hold raw wstETH — i.e. a withdraw/claim round trip
     *         must have completed first, since the Symbiotic position is locked as active balance until
     *         then. Pool-level mechanics, identical to the other strategies.
     * @param _wstethToBurn Amount of wstETH to burn.
     */
    function burnWsteth(uint256 _wstethToBurn) external {
        if (_wstethToBurn == 0) revert ZeroArgument("_wstethToBurn");

        IStrategyCallForwarder fwd = _getOrCreateCallForwarder(_msgSender());
        fwd.doCall(address(WSTETH), abi.encodeWithSelector(WSTETH.approve.selector, POOL, _wstethToBurn));
        fwd.doCall(POOL, abi.encodeWithSelector(StvStETHPool.burnWsteth.selector, _wstethToBurn));
    }

    /**
     * @notice Requests withdrawal from the underlying Pool WithdrawalQueue.
     * @dev Pool-level bookkeeping, independent of the Symbiotic position — identical mechanics to the
     *      other strategies. Call is executed via the caller's StrategyCallForwarder.
     * @param _recipient Recipient that will receive withdrawal proceeds.
     * @param _stvToWithdraw Amount of stv to withdraw.
     * @param _stethSharesToRebalance Amount of stETH shares to rebalance in the pool during withdrawal.
     * @return requestId Withdrawal request id returned by WithdrawalQueue.
     */
    function requestWithdrawalFromPool(address _recipient, uint256 _stvToWithdraw, uint256 _stethSharesToRebalance)
        external
        returns (uint256 requestId)
    {
        IStrategyCallForwarder fwd = _getOrCreateCallForwarder(_msgSender());

        bytes memory withdrawalData = fwd.doCall(
            address(StvStETHPool(payable(POOL)).WITHDRAWAL_QUEUE()),
            abi.encodeWithSelector(
                WithdrawalQueue.requestWithdrawal.selector, _recipient, _stvToWithdraw, _stethSharesToRebalance
            )
        );
        requestId = abi.decode(withdrawalData, (uint256));
    }

    // ================================================================================
    // VIEWS
    // ================================================================================

    /**
     * @notice The user's live, slashing-aware redeemable wstETH in the Symbiotic vault.
     * @dev Reads `activeBalanceOf` directly, so this DECREASES on slashing — the first non-monotonic
     *      `wstethOf` in the repo, intentionally (see the contract-level note). Consumers must not
     *      assume it only grows.
     */
    function wstethOf(address user) external view returns (uint256) {
        return SYMBIOTIC_VAULT.activeBalanceOf(address(getStrategyCallForwarderAddress(user)));
    }

    /**
     * @notice Worst-case wstETH a user could lose to slashing right now.
     * @dev In V1 a network can, in the limit, slash the entire pledged active balance, so the honest
     *      worst case is the full position. Surfaced for product-level risk disclosure.
     */
    function maxSlashableOf(address user) external view returns (uint256) {
        return SYMBIOTIC_VAULT.activeBalanceOf(address(getStrategyCallForwarderAddress(user)));
    }

    // ================================================================================
    // ICompositeChild
    // ================================================================================

    /// @inheritdoc ICompositeChild
    /// @dev Epoch-bounded: an exit is queued into a vault epoch and only claimable once it elapses.
    function exitModel() external pure returns (ExitModel) {
        return ExitModel.Epoch;
    }

    /// @inheritdoc ICompositeChild
    /// @dev The redeemable amount is the live, slashing-aware active balance (== {wstethOf}).
    function previewRedeemWsteth(address user) external view returns (uint256) {
        return SYMBIOTIC_VAULT.activeBalanceOf(address(getStrategyCallForwarderAddress(user)));
    }

    function stvOf(address user) external view returns (uint256) {
        return StvStETHPool(payable(POOL)).balanceOf(address(getStrategyCallForwarderAddress(user)));
    }

    function mintedStethSharesOf(address user) external view returns (uint256) {
        return StvStETHPool(payable(POOL)).mintedStethSharesOf(address(getStrategyCallForwarderAddress(user)));
    }

    function remainingMintingCapacitySharesOf(address user, uint256 ethToFund) external view returns (uint256) {
        return StvStETHPool(payable(POOL))
            .remainingMintingCapacitySharesOf(address(getStrategyCallForwarderAddress(user)), ethToFund);
    }

    /**
     * @notice Whether an exit request can be finalized now.
     * @dev False for unknown, already-finalized, or not-yet-matured requests. Front-ends should check
     *      this before submitting finalizeRequestExit to avoid doomed transactions.
     */
    function isClaimable(bytes32 requestId) external view returns (bool) {
        ExitRequest storage request = _exitRequests[requestId];
        if (request.user == address(0) || request.finalized) return false;
        return SYMBIOTIC_VAULT.currentEpoch() > request.epoch;
    }

    /**
     * @notice The earliest wall-clock timestamp at which `requestId` becomes claimable.
     * @dev Derives the epoch clock's genesis from the vault's `currentEpochStart`/`currentEpoch`. The
     *      request matures when the vault reaches epoch `request.epoch + 1`. Returns 0 for unknown or
     *      finalized requests.
     */
    function claimableAt(bytes32 requestId) external view returns (uint256) {
        ExitRequest storage request = _exitRequests[requestId];
        if (request.user == address(0) || request.finalized) return 0;

        uint256 duration = SYMBIOTIC_VAULT.epochDuration();
        uint256 genesis = SYMBIOTIC_VAULT.currentEpochStart() - SYMBIOTIC_VAULT.currentEpoch() * duration;
        return genesis + (request.epoch + 1) * duration;
    }

    /**
     * @notice Returns the stored exit request for `requestId`.
     */
    function getExitRequest(bytes32 requestId) external view returns (ExitRequest memory) {
        return _exitRequests[requestId];
    }

    // ================================================================================
    // RECOVERY
    // ================================================================================

    /**
     * @notice Transfers ERC20 tokens from the caller's StrategyCallForwarder to a recipient.
     * @dev Recovery helper for tokens sitting on the forwarder (e.g. claimed wstETH). Resolves the
     *      forwarder from msg.sender, so callers can only move their own forwarder's tokens.
     */
    function safeTransferERC20(address _token, address _recipient, uint256 _amount) external {
        if (_token == address(0)) revert ZeroArgument("_token");
        if (_recipient == address(0)) revert ZeroArgument("_recipient");
        if (_amount == 0) revert ZeroArgument("_amount");

        IStrategyCallForwarder fwd = _getOrCreateCallForwarder(_msgSender());
        fwd.safeTransferERC20(_token, _recipient, _amount);
    }

    /**
     * @notice Transfers ETH from the caller's StrategyCallForwarder to a recipient.
     * @dev Recovery helper for ETH left on the forwarder. Resolves the forwarder from msg.sender.
     */
    function safeTransferETH(address _recipient, uint256 _amount) external {
        if (_recipient == address(0)) revert ZeroArgument("_recipient");
        if (_amount == 0) revert ZeroArgument("_amount");

        IStrategyCallForwarder fwd = _getOrCreateCallForwarder(_msgSender());
        fwd.sendValue(payable(_recipient), _amount);
    }
}
