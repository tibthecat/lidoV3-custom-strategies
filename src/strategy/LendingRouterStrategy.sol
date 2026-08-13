// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {AllowList} from "src/AllowList.sol";
import {StvStETHPool} from "src/StvStETHPool.sol";
import {WithdrawalQueue} from "src/WithdrawalQueue.sol";
import {ICompositeChild} from "src/interfaces/ICompositeChild.sol";
import {IStrategy} from "src/interfaces/IStrategy.sol";
import {IStrategyCallForwarder} from "src/interfaces/IStrategyCallForwarder.sol";
import {IWstETH} from "src/interfaces/core/IWstETH.sol";
import {Call, ILendingVenueAdapter} from "src/interfaces/lending/ILendingVenueAdapter.sol";
import {RewardClaimable} from "src/strategy/RewardClaimable.sol";
import {StrategyCallForwarderRegistry} from "src/strategy/StrategyCallForwarderRegistry.sol";
import {FeaturePausable} from "src/utils/FeaturePausable.sol";

/**
 * @title LendingRouterStrategy
 * @notice Generalises AaveStrategy from "supply wstETH to Aave" to "supply wstETH to whichever of N
 *         admin-whitelisted lending venues is chosen", with the ability to migrate a user's position
 *         between venues.
 *
 * @dev Design philosophy (carried over from AaveStrategy): the contract does NOT decide where funds
 *      go and reads no venue APYs on-chain. It enforces that funds only ever sit in an
 *      admin-whitelisted venue, and exposes a `rebalance` entry point that a keeper (REBALANCE_ROLE)
 *      or the user calls with an explicit source and destination. Rate intelligence is off-chain;
 *      the contract provides the safety rails.
 *
 *      Venues are pluggable ILendingVenueAdapter contracts (see that interface): stateless,
 *      unprivileged, and returning `Call[]` calldata the user's StrategyCallForwarder executes, so
 *      custody never leaves the forwarder and a buggy adapter can at worst revert or lose value
 *      inside the forwarder. `rebalance` additionally asserts total wstETH did not fall beyond a
 *      configurable tolerance, as a backstop against a value-losing adapter or a compromised keeper.
 *
 *      A user may hold positions in multiple venues at once (a single venue's supply cap can bind);
 *      `wstethOf` sums live balances across a per-user active-venue bitmap. `burnWsteth`,
 *      `requestWithdrawalFromPool`, `finalizeRequestExit` and the pool-bookkeeping views are
 *      near-verbatim from AaveStrategy — they are venue-independent.
 *
 *      It also inherits RewardClaimable, so external incentives accruing to a user's forwarder
 *      (Merkl and friends) can be claimed and swept to that user. Both of its allowlists ship EMPTY
 *      and REWARD_MANAGER_ROLE is granted by nothing here — see that contract and the deploy doc.
 *
 *      Proxy notes (this contract is deployed behind OssifiableProxy and initialized by Factory):
 *        - all strategy storage is ERC-7201 namespaced (AaveStrategy uses plain slots; behind a
 *          proxy that is an upgrade hazard, so it is deliberately not copied);
 *        - the constructor's `_pauseFeature`/venue immutables only reach the *implementation*.
 *          `initialize` therefore (a) re-pauses SUPPLY_FEATURE on the proxy so the strategy actually
 *          ships PAUSED, and (b) seeds the venue registry from the constructor immutables. The
 *          timelock must grant SUPPLY_RESUME_ROLE and call `resumeSupply()` before the strategy
 *          works — nothing in src/ grants that role (documented in the deploy script).
 */
contract LendingRouterStrategy is
    IStrategy,
    ICompositeChild,
    RewardClaimable,
    AllowList,
    FeaturePausable,
    StrategyCallForwarderRegistry
{
    // ================================================================================
    // CONSTANTS / ROLES
    // ================================================================================

    /// @notice Feature flag id used by FeaturePausable to gate supply operations.
    bytes32 public constant SUPPLY_FEATURE = keccak256("SUPPLY_FEATURE");
    /// @notice Role that can pause supply operations.
    bytes32 public constant SUPPLY_PAUSE_ROLE = keccak256("SUPPLY_PAUSE_ROLE");
    /// @notice Role that can resume supply operations.
    bytes32 public constant SUPPLY_RESUME_ROLE = keccak256("SUPPLY_RESUME_ROLE");
    /// @notice Role (timelock) that manages the venue registry and rebalance parameters.
    bytes32 public constant VENUE_MANAGER_ROLE = keccak256("VENUE_MANAGER_ROLE");
    /// @notice Role (keeper) required to rebalance *another* user's position.
    bytes32 public constant REBALANCE_ROLE = keccak256("REBALANCE_ROLE");

    /// @notice Venue ids are packed into a uint256 bitmap, so at most 256 venues exist.
    uint16 internal constant MAX_VENUE_ID = 255;
    /// @notice Cap on venues seedable via the constructor/deployBytes (more via addVenue later).
    uint256 internal constant MAX_INITIAL_VENUES = 8;
    uint256 internal constant BPS_DENOMINATOR = 10_000;

    // ================================================================================
    // IMMUTABLES
    // ================================================================================

    address public immutable POOL;
    IWstETH public immutable WSTETH;

    /// @dev Cached from the pool purely to make RewardClaimable's protected-address set cheap and
    /// call-free. The pool contract IS the stv token, so POOL covers stv as well. WITHDRAWAL_QUEUE
    /// matters because a finalized request's owner can claim its ETH to an arbitrary recipient
    /// (`WithdrawalQueue.claimWithdrawal`), which no token-balance post-condition would catch.
    address public immutable STETH;
    address public immutable WITHDRAWAL_QUEUE;

    /// @dev Initial venue adapters, baked into the implementation at construction and copied into
    /// proxy storage by `initialize` (see proxy note). Venue ids are the array index 0..COUNT-1.
    /// Fixed slots because immutables cannot be arrays; MAX_INITIAL_VENUES caps the count.
    uint256 internal immutable INITIAL_VENUE_COUNT;
    address internal immutable IV0;
    address internal immutable IV1;
    address internal immutable IV2;
    address internal immutable IV3;
    address internal immutable IV4;
    address internal immutable IV5;
    address internal immutable IV6;
    address internal immutable IV7;
    uint16 internal immutable DEFAULT_VENUE_ID_SEED;

    // ================================================================================
    // STORAGE
    // ================================================================================

    struct ExitRequest {
        address user;
        uint256 wsteth;
        bool finalized;
    }

    /// @custom:storage-location erc7201:pool.storage.LendingRouterStrategy
    struct LendingRouterStorage {
        mapping(uint16 venueId => address adapter) adapters;
        mapping(uint16 venueId => bool enabled) venueEnabled;
        uint16 defaultVenueId;
        mapping(address user => uint256 bitmap) activeVenues;
        mapping(bytes32 requestId => ExitRequest request) exitRequests;
        mapping(address user => uint256 nonce) exitNonce;
        uint256 minRebalanceInterval;
        mapping(address user => uint256 timestamp) lastKeeperRebalanceAt;
        uint256 rebalanceToleranceBps;
        /// @dev Every registered venue adapter AND its position token, flattened into a set so
        /// RewardClaimable's protected-address check is O(1) instead of a 256-slot venue scan.
        /// Appended to the struct (never inserted) — the namespace is ERC-7201, so extending it is
        /// layout-safe. See _isProtectedAddress.
        mapping(address account => bool protected) venueProtected;
    }

    // keccak256(abi.encode(uint256(keccak256("pool.storage.LendingRouterStrategy")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant LENDING_ROUTER_STORAGE_LOCATION =
        0x9437fb97776267d2f9ba98129f83f155e7f7c29e18c7282b4ea68bd0a9f69e00;

    function _getStorage() internal pure returns (LendingRouterStorage storage $) {
        assembly {
            $.slot := LENDING_ROUTER_STORAGE_LOCATION
        }
    }

    // ================================================================================
    // ERRORS
    // ================================================================================

    error ZeroArgument(string name);
    error SupplyFailed();
    error ExitRequestNotFound();
    error NotRequestOwner();
    error ExitAlreadyFinalized();
    error VenueNotConfigured(uint16 venueId);
    error VenueAlreadyConfigured(uint16 venueId);
    error VenueNotEnabled(uint16 venueId);
    error VenueIdTooLarge(uint16 venueId);
    error AdapterAssetMismatch(address adapter, address asset);
    error InsufficientVenueBalance(uint256 shortfall);
    error RebalanceValueLoss(uint256 before, uint256 afterValue);
    error RebalanceCooldown(address user, uint256 readyAt);
    error ToleranceTooHigh(uint256 bps);
    error TooManyInitialVenues(uint256 count);
    error SameVenue(uint16 venueId);
    error AddressIsClaimAllowlisted(address account);

    // ================================================================================
    // EVENTS
    // ================================================================================

    event VenueAdded(uint16 indexed venueId, address adapter);
    event VenueEnabledSet(uint16 indexed venueId, bool enabled);
    event DefaultVenueSet(uint16 indexed venueId);
    event MinRebalanceIntervalSet(uint256 seconds_);
    event RebalanceToleranceSet(uint256 bps);
    event Rebalanced(
        address indexed user, uint16 indexed fromVenue, uint16 indexed toVenue, uint256 amount, address caller
    );

    // ================================================================================
    // CONSTRUCTOR / INITIALIZER
    // ================================================================================

    /**
     * @param strategyId_ StrategyCallForwarderRegistry salt seed.
     * @param strategyCallForwarderImpl_ Per-user forwarder implementation to clone.
     * @param pool_ The StvStETHPool this strategy mints against.
     * @param initialAdapters_ Venue adapters seeded at ids 0..len-1 (len <= MAX_INITIAL_VENUES).
     * @param defaultVenueId_ Venue used when supply() params are empty.
     * @param allowListEnabled_ Whether the strategy gates supply on the allowlist.
     */
    constructor(
        bytes32 strategyId_,
        address strategyCallForwarderImpl_,
        address pool_,
        address[] memory initialAdapters_,
        uint16 defaultVenueId_,
        bool allowListEnabled_
    ) StrategyCallForwarderRegistry(strategyId_, strategyCallForwarderImpl_) AllowList(allowListEnabled_) {
        if (pool_ == address(0)) revert ZeroArgument("pool");
        if (initialAdapters_.length > MAX_INITIAL_VENUES) revert TooManyInitialVenues(initialAdapters_.length);

        POOL = pool_;
        WSTETH = IWstETH(address(StvStETHPool(payable(pool_)).WSTETH()));
        STETH = address(StvStETHPool(payable(pool_)).STETH());
        WITHDRAWAL_QUEUE = address(StvStETHPool(payable(pool_)).WITHDRAWAL_QUEUE());

        INITIAL_VENUE_COUNT = initialAdapters_.length;
        IV0 = _at(initialAdapters_, 0);
        IV1 = _at(initialAdapters_, 1);
        IV2 = _at(initialAdapters_, 2);
        IV3 = _at(initialAdapters_, 3);
        IV4 = _at(initialAdapters_, 4);
        IV5 = _at(initialAdapters_, 5);
        IV6 = _at(initialAdapters_, 6);
        IV7 = _at(initialAdapters_, 7);
        DEFAULT_VENUE_ID_SEED = defaultVenueId_;

        _pauseFeature(SUPPLY_FEATURE);

        _disableInitializers();
    }

    function _at(address[] memory arr, uint256 i) private pure returns (address) {
        return i < arr.length ? arr[i] : address(0);
    }

    function _initialAdapter(uint256 i) private view returns (address) {
        if (i == 0) return IV0;
        if (i == 1) return IV1;
        if (i == 2) return IV2;
        if (i == 3) return IV3;
        if (i == 4) return IV4;
        if (i == 5) return IV5;
        if (i == 6) return IV6;
        return IV7;
    }

    /**
     * @notice Initializes roles, allowlist, pause state and the venue registry. Called once by
     *         Factory via proxy deployment.
     * @dev Re-pauses SUPPLY_FEATURE here (not only in the constructor) because the constructor writes
     *      to implementation storage, so the proxy would otherwise ship unpaused. Seeds the venue
     *      registry from the constructor immutables for the same reason.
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

        // Ship paused on the proxy (see @dev).
        _pauseFeature(SUPPLY_FEATURE);

        // Seed venues from the constructor immutables.
        LendingRouterStorage storage $ = _getStorage();
        uint256 count = INITIAL_VENUE_COUNT;
        for (uint256 i = 0; i < count; ++i) {
            address adapter = _initialAdapter(i);
            if (adapter == address(0)) revert ZeroArgument("initialAdapter");
            _registerVenue($, uint16(i), adapter);
        }
        $.defaultVenueId = DEFAULT_VENUE_ID_SEED;
    }

    // ================================================================================
    // PAUSE / RESUME
    // ================================================================================

    function pauseSupply() external onlyRole(SUPPLY_PAUSE_ROLE) {
        _pauseFeature(SUPPLY_FEATURE);
    }

    function resumeSupply() external onlyRole(SUPPLY_RESUME_ROLE) {
        _resumeFeature(SUPPLY_FEATURE);
    }

    // ================================================================================
    // VENUE REGISTRY (admin)
    // ================================================================================

    /// @notice Registers a new venue adapter at `id` and enables it. Reverts if `id` is already
    ///         configured, out of range, or the adapter's asset is not WSTETH.
    function addVenue(uint16 id, address adapter) external onlyRole(VENUE_MANAGER_ROLE) {
        LendingRouterStorage storage $ = _getStorage();
        if ($.adapters[id] != address(0)) revert VenueAlreadyConfigured(id);
        if (adapter == address(0)) revert ZeroArgument("adapter");
        _registerVenue($, id, adapter);
    }

    /// @notice Enables or disables a venue. Disabling blocks NEW supply into it but never blocks
    ///         exits or rebalances *out* of it (see supply/requestExitByWsteth/rebalance).
    function setVenueEnabled(uint16 id, bool enabled) external onlyRole(VENUE_MANAGER_ROLE) {
        LendingRouterStorage storage $ = _getStorage();
        if ($.adapters[id] == address(0)) revert VenueNotConfigured(id);
        $.venueEnabled[id] = enabled;
        emit VenueEnabledSet(id, enabled);
    }

    /// @notice Sets the venue used when supply() is called with empty params. Must be enabled.
    function setDefaultVenueId(uint16 id) external onlyRole(VENUE_MANAGER_ROLE) {
        LendingRouterStorage storage $ = _getStorage();
        if (!$.venueEnabled[id]) revert VenueNotEnabled(id);
        $.defaultVenueId = id;
        emit DefaultVenueSet(id);
    }

    /// @notice Minimum seconds between keeper-initiated rebalances of the same user. Self-rebalance
    ///         is exempt. Bounds a compromised keeper's ability to burn the operator's gas budget.
    function setMinRebalanceInterval(uint256 seconds_) external onlyRole(VENUE_MANAGER_ROLE) {
        _getStorage().minRebalanceInterval = seconds_;
        emit MinRebalanceIntervalSet(seconds_);
    }

    /// @notice Tolerance (bps of pre-rebalance total) by which a rebalance may reduce a user's total
    ///         wstETH before it reverts. Absorbs venue rounding; keep small.
    function setRebalanceToleranceBps(uint256 bps) external onlyRole(VENUE_MANAGER_ROLE) {
        if (bps > BPS_DENOMINATOR) revert ToleranceTooHigh(bps);
        _getStorage().rebalanceToleranceBps = bps;
        emit RebalanceToleranceSet(bps);
    }

    function _registerVenue(LendingRouterStorage storage $, uint16 id, address adapter) internal {
        if (id > MAX_VENUE_ID) revert VenueIdTooLarge(id);
        address venueAsset = ILendingVenueAdapter(adapter).asset();
        if (venueAsset != address(WSTETH)) revert AdapterAssetMismatch(adapter, venueAsset);

        // The adapter and its position token become protected addresses, so neither may already be
        // reward-claim allowlisted. Claiming re-checks protection at call time anyway, so this is
        // belt-and-braces — but it fails loudly here rather than leaving a silently dead entry.
        _protectVenueAddress($, adapter);
        address positionToken = ILendingVenueAdapter(adapter).positionToken();
        // Zero for venues whose position is internal accounting rather than an ERC20 (Morpho Blue).
        if (positionToken != address(0)) _protectVenueAddress($, positionToken);

        $.adapters[id] = adapter;
        $.venueEnabled[id] = true;
        emit VenueAdded(id, adapter);
        emit VenueEnabledSet(id, true);
    }

    function _protectVenueAddress(LendingRouterStorage storage $, address account) private {
        if (isClaimTargetAllowedForAny(account) || isRewardTokenAllowed(account)) {
            revert AddressIsClaimAllowlisted(account);
        }
        $.venueProtected[account] = true;
    }

    // ================================================================================
    // SUPPLY
    // ================================================================================

    /// @notice Preview whether a supply call would currently succeed (pause + allowlist only).
    function previewSupply(address msgSender) public view returns (bool success) {
        if (isFeaturePaused(SUPPLY_FEATURE)) return false;
        if (ALLOW_LIST_ENABLED && !isAllowListed(msgSender)) return false;
        return true;
    }

    /**
     * @notice Deposits ETH for stv and/or mints wstETH and supplies it into a venue.
     * @param referral Referral passed through to the pool.
     * @param wstethToMint Amount of wstETH to mint from the pool and supply into the venue.
     * @param params abi.encode(uint16 venueId); empty => defaultVenueId.
     * @return stv Minted stv (from the ETH deposit leg, if any).
     */
    function supply(address referral, uint256 wstethToMint, bytes calldata params)
        external
        payable
        returns (uint256 stv)
    {
        if (msg.value == 0 && wstethToMint == 0) revert ZeroArgument("msg.value and wstethToMint");

        address user = _msgSender();
        if (!previewSupply(user)) revert SupplyFailed();

        LendingRouterStorage storage $ = _getStorage();
        uint16 venueId = params.length == 0 ? $.defaultVenueId : abi.decode(params, (uint16));
        address adapter = $.adapters[venueId];
        if (adapter == address(0)) revert VenueNotConfigured(venueId);
        if (!$.venueEnabled[venueId]) revert VenueNotEnabled(venueId);

        IStrategyCallForwarder fwd = _getOrCreateCallForwarder(user);

        if (msg.value > 0) {
            stv = StvStETHPool(payable(POOL)).depositETH{value: msg.value}(address(fwd), referral);
        }

        if (wstethToMint > 0) {
            fwd.doCall(POOL, abi.encodeWithSelector(StvStETHPool.mintWsteth.selector, wstethToMint));
            _executeCalls(fwd, ILendingVenueAdapter(adapter).supplyCalls(wstethToMint, address(fwd)));
            _markVenueActive($, user, venueId);
        }

        emit StrategySupplied(user, referral, msg.value, stv, wstethToMint, params);
    }

    // ================================================================================
    // REBALANCE
    // ================================================================================

    /**
     * @notice Moves `amount` wstETH of `user`'s position from `fromVenue` to `toVenue`.
     * @dev If `user != _msgSender()` this is a keeper action: requires REBALANCE_ROLE and is subject
     *      to the per-user cooldown. Self-rebalance is unrestricted and exempt from the cooldown.
     *      `toVenue` must be enabled; `fromVenue` need not be (so positions can always be migrated
     *      out of a disabled venue). Reverts if the user's total wstETH falls beyond the tolerance.
     */
    function rebalance(address user, uint16 fromVenue, uint16 toVenue, uint256 amount) external {
        _rebalance(user, fromVenue, toVenue, amount);
    }

    /**
     * @notice Keeper-only batch migration: moves each user's *entire* `from` balance into `to`.
     * @dev Always a keeper action (REBALANCE_ROLE), even if a user appears in the list.
     */
    function rebalanceBatch(address[] calldata users, uint16 from, uint16 to) external onlyRole(REBALANCE_ROLE) {
        for (uint256 i = 0; i < users.length; ++i) {
            uint256 bal = _venueBalance(users[i], from);
            if (bal == 0) continue;
            _rebalance(users[i], from, to, bal);
        }
    }

    function _rebalance(address user, uint16 fromVenue, uint16 toVenue, uint256 amount) internal {
        if (amount == 0) revert ZeroArgument("amount");
        if (fromVenue == toVenue) revert SameVenue(fromVenue);

        LendingRouterStorage storage $ = _getStorage();

        // Authorization + gas-grief cooldown for the keeper case. The cooldown only applies once a
        // prior keeper rebalance exists (lastKeeperRebalanceAt != 0), so the first keeper action for
        // a user is never blocked regardless of the current block timestamp.
        if (user != _msgSender()) {
            _checkRole(REBALANCE_ROLE, _msgSender());
            uint256 last = $.lastKeeperRebalanceAt[user];
            if (last != 0) {
                uint256 readyAt = last + $.minRebalanceInterval;
                if (block.timestamp < readyAt) revert RebalanceCooldown(user, readyAt);
            }
            $.lastKeeperRebalanceAt[user] = block.timestamp;
        }

        address fromAdapter = $.adapters[fromVenue];
        address toAdapter = $.adapters[toVenue];
        if (fromAdapter == address(0)) revert VenueNotConfigured(fromVenue);
        if (toAdapter == address(0)) revert VenueNotConfigured(toVenue);
        // Can never move funds INTO a disabled venue; can always move OUT of one.
        if (!$.venueEnabled[toVenue]) revert VenueNotEnabled(toVenue);

        IStrategyCallForwarder fwd = _getOrCreateCallForwarder(user);
        uint256 before = _wstethOf($, user, address(fwd));

        _executeCalls(fwd, ILendingVenueAdapter(fromAdapter).withdrawCalls(amount, address(fwd)));
        _executeCalls(fwd, ILendingVenueAdapter(toAdapter).supplyCalls(amount, address(fwd)));

        _markVenueActive($, user, toVenue);
        if (ILendingVenueAdapter(fromAdapter).balanceOf(address(fwd)) == 0) {
            _markVenueInactive($, user, fromVenue);
        }

        uint256 afterValue = _wstethOf($, user, address(fwd));
        uint256 minAfter = before - (before * $.rebalanceToleranceBps / BPS_DENOMINATOR);
        if (afterValue < minAfter) revert RebalanceValueLoss(before, afterValue);

        emit Rebalanced(user, fromVenue, toVenue, amount, _msgSender());
    }

    // ================================================================================
    // EXIT PATH
    // ================================================================================

    /**
     * @notice Withdraws `_wsteth` of the caller's venue position(s) back to raw wstETH at the
     *         forwarder, then records a request that finalizeRequestExit can complete.
     * @dev Draws across venues in `_params` order (abi.encode(uint16[] drawOrder)); empty => the
     *      caller's active-venue order. Exits are never blocked by a venue being disabled. Like
     *      AaveStrategy, the underlying withdrawal is synchronous, so the request refers to a settled
     *      amount and finalizeRequestExit is bookkeeping only.
     * @param _wsteth Total wstETH to withdraw across venues.
     * @param _params abi.encode(uint16[] drawOrder), or empty for the active-venue order.
     * @return requestId The Strategy request id.
     */
    function requestExitByWsteth(uint256 _wsteth, bytes calldata _params) external returns (bytes32 requestId) {
        if (_wsteth == 0) revert ZeroArgument("_wsteth");

        address user = _msgSender();
        LendingRouterStorage storage $ = _getStorage();
        IStrategyCallForwarder fwd = _getOrCreateCallForwarder(user);

        uint16[] memory drawOrder = _params.length == 0 ? _activeVenueList($, user) : abi.decode(_params, (uint16[]));

        uint256 remaining = _wsteth;
        for (uint256 i = 0; i < drawOrder.length && remaining > 0; ++i) {
            uint16 venueId = drawOrder[i];
            address adapter = $.adapters[venueId];
            if (adapter == address(0)) continue;

            uint256 bal = ILendingVenueAdapter(adapter).balanceOf(address(fwd));
            if (bal == 0) continue;

            uint256 draw = bal < remaining ? bal : remaining;
            _executeCalls(fwd, ILendingVenueAdapter(adapter).withdrawCalls(draw, address(fwd)));
            remaining -= draw;

            if (bal == draw) _markVenueInactive($, user, venueId);
        }
        if (remaining > 0) revert InsufficientVenueBalance(remaining);

        requestId = keccak256(abi.encode(user, _wsteth, $.exitNonce[user]++, block.timestamp));
        $.exitRequests[requestId] = ExitRequest({user: user, wsteth: _wsteth, finalized: false});

        emit StrategyExitRequested(user, requestId, _wsteth, _params);
    }

    /// @notice Completes a previously requested exit (idempotency-checked bookkeeping; the venue
    ///         withdrawal already happened in requestExitByWsteth).
    function finalizeRequestExit(bytes32 requestId) external {
        LendingRouterStorage storage $ = _getStorage();
        ExitRequest storage request = $.exitRequests[requestId];
        if (request.user == address(0)) revert ExitRequestNotFound();
        if (request.user != _msgSender()) revert NotRequestOwner();
        if (request.finalized) revert ExitAlreadyFinalized();

        request.finalized = true;
        emit StrategyExitFinalized(request.user, requestId, request.wsteth);
    }

    /// @notice Burns wstETH held at the caller's forwarder to reduce pool minted-stETH-share debt.
    ///         Venue-independent; identical to AaveStrategy.burnWsteth.
    function burnWsteth(uint256 _wstethToBurn) external {
        if (_wstethToBurn == 0) revert ZeroArgument("_wstethToBurn");

        IStrategyCallForwarder fwd = _getOrCreateCallForwarder(_msgSender());
        fwd.doCall(address(WSTETH), abi.encodeWithSelector(WSTETH.approve.selector, POOL, _wstethToBurn));
        fwd.doCall(POOL, abi.encodeWithSelector(StvStETHPool.burnWsteth.selector, _wstethToBurn));
    }

    /// @notice Requests withdrawal from the pool's WithdrawalQueue. Venue-independent; identical to
    ///         AaveStrategy.requestWithdrawalFromPool.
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

    /// @notice Total live wstETH the user holds summed across their active venues.
    /// @dev `public` rather than `external` only so it can satisfy RewardClaimable's virtual
    ///      declaration (widening external->public on override leaves the ABI and selector intact).
    function wstethOf(address user) public view override(IStrategy, RewardClaimable) returns (uint256) {
        return _wstethOf(_getStorage(), user, address(getStrategyCallForwarderAddress(user)));
    }

    /// @notice Live wstETH the user holds in a single venue.
    function venueBalanceOf(address user, uint16 venueId) external view returns (uint256) {
        return _venueBalance(user, venueId);
    }

    // ================================================================================
    // ICompositeChild
    // ================================================================================

    /// @inheritdoc ICompositeChild
    /// @dev Lending-venue withdrawals are synchronous — see requestExitByWsteth.
    function exitModel() external pure returns (ExitModel) {
        return ExitModel.Sync;
    }

    /// @inheritdoc ICompositeChild
    /// @dev Synchronous strategy: the redeemable amount is the live balance summed across venues.
    function previewRedeemWsteth(address user) external view returns (uint256) {
        return _wstethOf(_getStorage(), user, address(getStrategyCallForwarderAddress(user)));
    }

    /// @inheritdoc ICompositeChild
    /// @dev The venue withdrawal already settled in requestExitByWsteth, so any live (non-finalized)
    ///      request is claimable immediately.
    function isClaimable(bytes32 requestId) external view returns (bool) {
        ExitRequest storage request = _getStorage().exitRequests[requestId];
        return request.user != address(0) && !request.finalized;
    }

    /// @notice Bitmap of the venue ids the user currently has a position in.
    function activeVenuesOf(address user) external view returns (uint256 bitmap) {
        return _getStorage().activeVenues[user];
    }

    function adapterOf(uint16 venueId) external view returns (address) {
        return _getStorage().adapters[venueId];
    }

    function isVenueEnabled(uint16 venueId) external view returns (bool) {
        return _getStorage().venueEnabled[venueId];
    }

    function defaultVenueId() external view returns (uint16) {
        return _getStorage().defaultVenueId;
    }

    function minRebalanceInterval() external view returns (uint256) {
        return _getStorage().minRebalanceInterval;
    }

    function rebalanceToleranceBps() external view returns (uint256) {
        return _getStorage().rebalanceToleranceBps;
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

    // ================================================================================
    // RewardClaimable HOOKS
    // ================================================================================

    /// @inheritdoc RewardClaimable
    /// @dev Reads the registry's lazy-deploy mapping rather than the CREATE2 prediction, so a claim
    ///      for a user who never supplied reverts instead of materialising an empty forwarder.
    function _existingCallForwarder(address user) internal view override returns (address) {
        return address(_getCallForwarderRegistryStorage().userCallForwarder[_generateSalt(user)]);
    }

    /// @inheritdoc RewardClaimable
    /// @dev Enumerated: the pool (which IS the stv token), wstETH, stETH, the withdrawal queue,
    ///      this strategy, and every registered venue adapter plus its position token (maintained
    ///      as a set by _registerVenue).
    ///
    ///      NOT enumerated, and deliberately so: the Dashboard, the StakingVault, and the pool's
    ///      Distributor. A forwarder holds no roles on any of them, so a call it makes there cannot
    ///      move the forwarder's value; adding them would cost immutables for no reachable risk.
    ///      Venues registered on OTHER strategies are likewise not visible here — this set is
    ///      per-strategy, which is correct, because a forwarder is per-strategy too.
    function _isProtectedAddress(address account) internal view override returns (bool) {
        return account == POOL || account == address(WSTETH) || account == STETH || account == WITHDRAWAL_QUEUE
            || account == address(this) || _getStorage().venueProtected[account];
    }

    /// @inheritdoc RewardClaimable
    /// @dev wstETH and stETH cover the raw-asset window between requestExitByWsteth and
    ///      burnWsteth, when the position sits at the forwarder and `wstethOf` reads zero. stv
    ///      (the pool token) covers the deposited-but-not-yet-supplied leg.
    function _protectedTokens() internal view override returns (address[] memory tokens) {
        tokens = new address[](3);
        tokens[0] = address(WSTETH);
        tokens[1] = POOL;
        tokens[2] = STETH;
    }

    // ================================================================================
    // INTERNAL HELPERS
    // ================================================================================

    function _executeCalls(IStrategyCallForwarder fwd, Call[] memory calls) internal {
        for (uint256 i = 0; i < calls.length; ++i) {
            fwd.doCall(calls[i].target, calls[i].data);
        }
    }

    function _venueBalance(address user, uint16 venueId) internal view returns (uint256) {
        address adapter = _getStorage().adapters[venueId];
        if (adapter == address(0)) return 0;
        return ILendingVenueAdapter(adapter).balanceOf(address(getStrategyCallForwarderAddress(user)));
    }

    function _wstethOf(LendingRouterStorage storage $, address user, address fwd) internal view returns (uint256 sum) {
        uint256 bitmap = $.activeVenues[user];
        while (bitmap != 0) {
            uint16 venueId = uint16(_lsb(bitmap));
            bitmap &= bitmap - 1; // clear lowest set bit
            address adapter = $.adapters[venueId];
            if (adapter != address(0)) {
                sum += ILendingVenueAdapter(adapter).balanceOf(fwd);
            }
        }
    }

    function _activeVenueList(LendingRouterStorage storage $, address user)
        internal
        view
        returns (uint16[] memory list)
    {
        uint256 bitmap = $.activeVenues[user];
        uint256 n = _popcount(bitmap);
        list = new uint16[](n);
        uint256 idx = 0;
        while (bitmap != 0) {
            list[idx++] = uint16(_lsb(bitmap));
            bitmap &= bitmap - 1;
        }
    }

    function _markVenueActive(LendingRouterStorage storage $, address user, uint16 venueId) internal {
        $.activeVenues[user] |= (uint256(1) << venueId);
    }

    function _markVenueInactive(LendingRouterStorage storage $, address user, uint16 venueId) internal {
        $.activeVenues[user] &= ~(uint256(1) << venueId);
    }

    /// @dev Index of the lowest set bit (assumes x != 0).
    function _lsb(uint256 x) internal pure returns (uint256 i) {
        while (x & 1 == 0) {
            x >>= 1;
            ++i;
        }
    }

    function _popcount(uint256 x) internal pure returns (uint256 c) {
        while (x != 0) {
            x &= x - 1;
            ++c;
        }
    }
}
