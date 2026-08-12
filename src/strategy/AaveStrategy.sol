// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {AllowList} from "src/AllowList.sol";
import {StvStETHPool} from "src/StvStETHPool.sol";
import {WithdrawalQueue} from "src/WithdrawalQueue.sol";
import {ICompositeChild} from "src/interfaces/ICompositeChild.sol";
import {IStrategy} from "src/interfaces/IStrategy.sol";
import {IStrategyCallForwarder} from "src/interfaces/IStrategyCallForwarder.sol";
import {IAavePool} from "src/interfaces/aave/IAavePool.sol";
import {IWstETH} from "src/interfaces/core/IWstETH.sol";
import {StrategyCallForwarderRegistry} from "src/strategy/StrategyCallForwarderRegistry.sol";
import {FeaturePausable} from "src/utils/FeaturePausable.sol";

/**
 * @title AaveStrategy
 * @notice Minimal supply-only strategy: mints wstETH from the pool and supplies it to Aave v3,
 *         holding aTokens in the user's per-account StrategyCallForwarder.
 * @dev Phase 2 of the roadmap. Mirrors MellowStrategy's AllowList + FeaturePausable +
 *      StrategyCallForwarderRegistry wiring so the admin/pause machinery Factory.sol relies on
 *      (via initialize()) actually works.
 *
 *      Design decision (resolved from Phase 1's open question): `wstethOf()` reads the live
 *      aWSTETH balance held at the forwarder rather than a mint-time snapshot. aTokens rebase
 *      upward with accrued interest, so a frozen snapshot would under-report the real redeemable
 *      amount as soon as any yield accrues. This mirrors MellowStrategy.wstethOf(), which also
 *      reads a live balance (WSTETH.balanceOf(forwarder)) rather than trusting any cached value.
 *
 *      Design decision (aToken address): the aWSTETH token address is passed in explicitly at
 *      construction time rather than derived on-chain via AAVE_POOL.getReserveData(WSTETH). Aave
 *      v3's ReserveData/ReserveDataLegacy struct layout has changed across protocol versions
 *      (v3.0 -> v3.2 -> v3.4, with fields deprecated/reordered along the way), so decoding it here
 *      would silently couple this contract's correctness to whichever exact Aave fork/version is
 *      live at AAVE_POOL. The aToken address for a given (pool, asset) pair is effectively a fixed
 *      deployment constant, so passing it in avoids that fragility entirely.
 */
contract AaveStrategy is IStrategy, ICompositeChild, AllowList, FeaturePausable, StrategyCallForwarderRegistry {
    // ================================================================================
    // CONSTANTS / ROLES
    // ================================================================================

    /// @notice Feature flag id used by FeaturePausable to gate supply operations.
    bytes32 public constant SUPPLY_FEATURE = keccak256("SUPPLY_FEATURE");
    /// @notice Role that can pause supply operations.
    bytes32 public constant SUPPLY_PAUSE_ROLE = keccak256("SUPPLY_PAUSE_ROLE");
    /// @notice Role that can resume supply operations.
    bytes32 public constant SUPPLY_RESUME_ROLE = keccak256("SUPPLY_RESUME_ROLE");

    // ================================================================================
    // IMMUTABLES
    // ================================================================================

    address public immutable POOL;
    IWstETH public immutable WSTETH;
    IAavePool public immutable AAVE_POOL;
    /// @notice The Aave v3 aToken for WSTETH (i.e. "aWSTETH") on AAVE_POOL. See constructor note.
    IERC20 public immutable A_WSTETH;

    // ================================================================================
    // STORAGE
    // ================================================================================

    struct ExitRequest {
        address user;
        uint256 wsteth;
        bool finalized;
    }

    /// @dev Aave v3's withdraw() is synchronous — unlike Mellow's async redeem queue, there is no
    /// underlying delay to wait out. The actual Aave withdrawal is executed inside
    /// requestExitByWsteth (see below), so by the time a request exists here it already refers to
    /// a completed, settled amount. This mapping exists purely so finalizeRequestExit can satisfy
    /// IStrategy's two-step request/finalize shape (for interface uniformity with async
    /// strategies) idempotently, without a second external call.
    mapping(bytes32 requestId => ExitRequest) internal _exitRequests;
    uint256 internal _exitNonce;

    // ================================================================================
    // ERRORS
    // ================================================================================

    error ZeroArgument(string name);
    error SupplyFailed();
    error ExitRequestNotFound();
    error NotRequestOwner();
    error ExitAlreadyFinalized();

    // ================================================================================
    // CONSTRUCTOR / INITIALIZER
    // ================================================================================

    constructor(
        bytes32 strategyId_,
        address strategyCallForwarderImpl_,
        address pool_,
        address aavePool_,
        address aToken_,
        bool allowListEnabled_
    ) StrategyCallForwarderRegistry(strategyId_, strategyCallForwarderImpl_) AllowList(allowListEnabled_) {
        if (pool_ == address(0)) revert ZeroArgument("pool");
        if (aavePool_ == address(0)) revert ZeroArgument("aavePool");
        if (aToken_ == address(0)) revert ZeroArgument("aToken");

        POOL = pool_;
        WSTETH = IWstETH(address(StvStETHPool(payable(pool_)).WSTETH()));
        AAVE_POOL = IAavePool(aavePool_);
        A_WSTETH = IERC20(aToken_);

        _pauseFeature(SUPPLY_FEATURE);

        _disableInitializers();
    }

    /**
     * @notice Initializes roles and AccessControl state. Called once by Factory.sol via proxy
     *         deployment, mirroring MellowStrategy's pattern.
     * @param admin_ Address receiving DEFAULT_ADMIN_ROLE (the pool's timelock).
     * @param supplyPauser_ Optional address receiving SUPPLY_PAUSE_ROLE (0x0 if none, e.g. in tests).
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

    // ================================================================================
    // SUPPLY
    // ================================================================================

    /**
     * @notice Preview whether a supply call would currently succeed.
     * @dev No share-price math needed here (unlike Mellow) — Aave supply is a synchronous 1:1
     *      wstETH-in/aToken-out flow, so this only needs to check pause + allowlist state.
     */
    function previewSupply(address msgSender) public view returns (bool success) {
        if (isFeaturePaused(SUPPLY_FEATURE)) return false;
        if (ALLOW_LIST_ENABLED && !isAllowListed(msgSender)) return false;
        return true;
    }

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
                address(WSTETH), abi.encodeWithSelector(WSTETH.approve.selector, address(AAVE_POOL), wstethToMint)
            );
            fwd.doCall(
                address(AAVE_POOL),
                abi.encodeWithSelector(
                    AAVE_POOL.supply.selector, address(WSTETH), wstethToMint, address(fwd), uint16(0)
                )
            );
        }

        emit StrategySupplied(user, referral, msg.value, stv, wstethToMint, params);
    }

    // ================================================================================
    // VIEWS
    // ================================================================================

    /// @notice Returns the live aWSTETH balance held by the user's forwarder on Aave. Rebases
    /// upward with accrued Aave interest — see contract-level @dev note for why this reads a live
    /// balance rather than a mint-time snapshot.
    function wstethOf(address user) external view returns (uint256) {
        return A_WSTETH.balanceOf(address(getStrategyCallForwarderAddress(user)));
    }

    function stvOf(address user) external view returns (uint256) {
        return StvStETHPool(payable(POOL)).balanceOf(address(getStrategyCallForwarderAddress(user)));
    }

    // ================================================================================
    // ICompositeChild
    // ================================================================================

    /// @inheritdoc ICompositeChild
    /// @dev Aave's withdraw() is synchronous — see the exit-path notes below.
    function exitModel() external pure returns (ExitModel) {
        return ExitModel.Sync;
    }

    /// @inheritdoc ICompositeChild
    /// @dev Synchronous strategy: the redeemable amount is exactly the live aWSTETH balance.
    function previewRedeemWsteth(address user) external view returns (uint256) {
        return A_WSTETH.balanceOf(address(getStrategyCallForwarderAddress(user)));
    }

    /// @inheritdoc ICompositeChild
    /// @dev The Aave withdrawal already settled in requestExitByWsteth, so any live (non-finalized)
    ///      request is claimable immediately.
    function isClaimable(bytes32 requestId) external view returns (bool) {
        ExitRequest storage request = _exitRequests[requestId];
        return request.user != address(0) && !request.finalized;
    }

    function mintedStethSharesOf(address user) external view returns (uint256) {
        return StvStETHPool(payable(POOL)).mintedStethSharesOf(address(getStrategyCallForwarderAddress(user)));
    }

    function remainingMintingCapacitySharesOf(address user, uint256 ethToFund) external view returns (uint256) {
        return StvStETHPool(payable(POOL))
            .remainingMintingCapacitySharesOf(address(getStrategyCallForwarderAddress(user)), ethToFund);
    }

    // ================================================================================
    // WITHDRAWAL FROM POOL
    // ================================================================================

    /**
     * @notice Requests withdrawal from the underlying Pool WithdrawalQueue.
     * @dev Pool-level withdrawal, independent of the Aave supply position — identical mechanics
     *      to MellowStrategy's version since this operates on stv/stETH-share bookkeeping in the
     *      Pool itself, not on anything Aave-specific. Call is executed via the caller's
     *      StrategyCallForwarder.
     * @param _recipient Recipient that will receive withdrawal proceeds (as defined by WithdrawalQueue semantics).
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
    // EXIT PATH
    // ================================================================================

    /**
     * @notice Withdraws `_wsteth` aWSTETH from Aave back to raw wstETH held at the caller's
     *         forwarder, and records a request that finalizeRequestExit can complete.
     * @dev See contract-level @dev note: Aave's withdraw() is synchronous, so — unlike Mellow,
     *      where the actual redeem happens asynchronously and only claim() (called from
     *      finalizeRequestExit) transfers funds — the real work happens here, not in
     *      finalizeRequestExit. `requestId` is a locally-generated id (not an Aave-native
     *      concept), since Aave itself has no request/ticket abstraction for withdrawals.
     * @param _wsteth Amount of wstETH (in aWSTETH terms) to withdraw from Aave.
     * @param _params Opaque data forwarded to the StrategyExitRequested event.
     * @return requestId The Strategy request id, to be passed to finalizeRequestExit.
     */
    function requestExitByWsteth(uint256 _wsteth, bytes calldata _params) external returns (bytes32 requestId) {
        if (_wsteth == 0) revert ZeroArgument("_wsteth");

        address user = _msgSender();
        IStrategyCallForwarder fwd = _getOrCreateCallForwarder(user);

        bytes memory result = fwd.doCall(
            address(AAVE_POOL),
            abi.encodeWithSelector(AAVE_POOL.withdraw.selector, address(WSTETH), _wsteth, address(fwd))
        );
        uint256 withdrawn = abi.decode(result, (uint256));

        requestId = keccak256(abi.encode(user, withdrawn, _exitNonce++, block.timestamp));
        _exitRequests[requestId] = ExitRequest({user: user, wsteth: withdrawn, finalized: false});

        emit StrategyExitRequested(user, requestId, withdrawn, _params);
    }

    /**
     * @notice Completes a previously requested exit.
     * @dev The underlying Aave withdrawal already happened in requestExitByWsteth (see above);
     *      this is an idempotency-checked bookkeeping step only, kept so callers driving multiple
     *      strategy types through the same IStrategy interface don't need to special-case Aave's
     *      synchronous settlement.
     * @param requestId The Strategy request id returned by requestExitByWsteth.
     */
    function finalizeRequestExit(bytes32 requestId) external {
        ExitRequest storage request = _exitRequests[requestId];
        if (request.user == address(0)) revert ExitRequestNotFound();
        if (request.user != _msgSender()) revert NotRequestOwner();
        if (request.finalized) revert ExitAlreadyFinalized();

        request.finalized = true;
        emit StrategyExitFinalized(request.user, requestId, request.wsteth);
    }

    /**
     * @notice Burns wstETH held at the caller's forwarder to reduce the pool-level minted-stETH-
     *         share debt. Identical mechanics to MellowStrategy.burnWsteth — pool-level, not
     *         Aave-specific. Expects the forwarder to already hold raw (unwrapped) wstETH, e.g.
     *         from a prior requestExitByWsteth call.
     * @param _wstethToBurn Amount of wstETH to burn.
     */
    function burnWsteth(uint256 _wstethToBurn) external {
        if (_wstethToBurn == 0) revert ZeroArgument("_wstethToBurn");

        IStrategyCallForwarder fwd = _getOrCreateCallForwarder(_msgSender());
        fwd.doCall(address(WSTETH), abi.encodeWithSelector(WSTETH.approve.selector, POOL, _wstethToBurn));
        fwd.doCall(POOL, abi.encodeWithSelector(StvStETHPool.burnWsteth.selector, _wstethToBurn));
    }
}
