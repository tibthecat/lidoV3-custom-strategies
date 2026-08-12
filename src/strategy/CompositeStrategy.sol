// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {AllowList} from "src/AllowList.sol";
import {StvStETHPool} from "src/StvStETHPool.sol";
import {ICompositeChild} from "src/interfaces/ICompositeChild.sol";
import {IStrategy} from "src/interfaces/IStrategy.sol";
import {IStrategyCallForwarder} from "src/interfaces/IStrategyCallForwarder.sol";
import {IWstETH} from "src/interfaces/core/IWstETH.sol";
import {OssifiableProxy} from "src/proxy/OssifiableProxy.sol";
import {StrategyCallForwarderRegistry} from "src/strategy/StrategyCallForwarderRegistry.sol";
import {FeaturePausable} from "src/utils/FeaturePausable.sol";

/**
 * @title CompositeStrategy
 * @notice A meta-strategy that owns NO venue integration of its own. It splits a user's supply across
 *         N child strategies by configured weight and fans exits back out. `IStrategy` in,
 *         `IStrategy` out — the composite pattern. This lifts the "one pool = one strategy" limit
 *         (`Factory.createPoolStart` takes exactly one strategy factory) without touching `Factory`:
 *         from the factory's point of view the composite is just another `IStrategyFactory`.
 *
 * @dev CHILDREN can be synchronous (`AaveStrategy`, `LendingRouterStrategy` — the exit settles inside
 *      `requestExitByWsteth`) or asynchronous/epoch-bounded (`SymbioticStrategy` — the exit is queued
 *      into a vault epoch and only claimable once it elapses). `finalizeRequestExit` runs a
 *      partial-settlement state machine: it gates each child sub-request on `ICompositeChild.isClaimable`,
 *      settles the ready ones, and leaves the rest for a later call — so an exit spanning a sync and an
 *      epoch child settles the sync leg immediately and the epoch leg once its epoch matures.
 *      `settlementStatusOf` reports (settled, total) sub-requests. (Milestone 1 shipped the sync path;
 *      Milestone 2 added the async/epoch path — the storage and gating were shaped for it from the start.)
 *
 *      CUSTODY MODEL (option b, decided). The composite is "the user" from each child's perspective:
 *      the composite's per-user forwarder `forwarder_C` calls `child.supply(...)`, so each child sees
 *      a normal `_msgSender()` (== `forwarder_C`) and keys its own forwarder `forwarder_A` on it. This
 *      composes today's audited children with zero modification. A user's position therefore lives in
 *      a two-level forwarder chain: user -> forwarder_C -> {forwarder_A per child}. Only `forwarder_C`
 *      (owned by this contract) can drive the child positions, so per-user isolation holds.
 *
 *      CONSTRAINT 7 — child allowlisting (resolved: "route all depositETH through the composite").
 *      `StvPool._deposit` allowlist-checks `msg.sender` (the direct caller of `depositETH`). Only the
 *      composite proxy is allowlisted by `Factory` — the children are not. So the composite itself
 *      performs the ETH-deposit leg (`pool.depositETH{value}(forwarder_A, referral)` — msg.sender is
 *      the allowlisted composite), depositing each weight-slice straight to the relevant child
 *      forwarder, and then calls `child.supply(referral, wstethSlice, params)` with `msg.value == 0`.
 *      Children only mint (`mintWsteth`, not allowlist-gated) and supply into their venue against the
 *      pre-funded forwarder. Consequently `Factory`, the commitment hash, and the pool's allowlist
 *      semantics are all untouched, AND children must be deployed with their OWN allowlist disabled
 *      (they would otherwise reject `forwarder_C`, which is not on the child allowlist) — the composite
 *      is the single allowlist gate. `CompositeStrategyFactory` enforces the child-allowlist rule.
 *
 *      EXIT LATENCY is the max over children (a composite is only fully exited once its slowest child
 *      settles). In Milestone 1 every child is synchronous, so this is immediate; mixing in an
 *      epoch/async child later makes the whole product epoch/async-bounded. A paused or broken child
 *      must never block exits from the others: the exit and finalize fan-outs are best-effort
 *      (try/catch per child), and `skipChildRequest` is an admin escape hatch for a permanently stuck
 *      sub-request.
 *
 *      WEIGHT DRIFT is accepted. Children accrue at different rates, so realized weights diverge from
 *      targets continuously. `setWeights` reweights NEW flow only; existing positions are never moved
 *      between children (that is not atomic across heterogeneous exit models). `wstethOf` sums live
 *      child balances with no caching or "max seen" logic — it can DECREASE if a child can lose
 *      principal, and callers must tolerate that.
 *
 *      Proxy notes: deployed behind `OssifiableProxy` and initialized by `Factory` via
 *      `initialize(admin, supplyPauser)`. All strategy storage is ERC-7201 namespaced. The strategy
 *      ships PAUSED (constructor + `initialize` both pause `SUPPLY_FEATURE`); nothing in `src/` grants
 *      `SUPPLY_RESUME_ROLE`, so the deploy script must grant it and resume the composite AND every
 *      child (each child ships paused too).
 */
contract CompositeStrategy is IStrategy, AllowList, FeaturePausable, StrategyCallForwarderRegistry {
    // ================================================================================
    // CONSTANTS / ROLES
    // ================================================================================

    /// @notice Feature flag id used by FeaturePausable to gate supply operations.
    bytes32 public constant SUPPLY_FEATURE = keccak256("SUPPLY_FEATURE");
    /// @notice Role that can pause supply operations.
    bytes32 public constant SUPPLY_PAUSE_ROLE = keccak256("SUPPLY_PAUSE_ROLE");
    /// @notice Role that can resume supply operations.
    bytes32 public constant SUPPLY_RESUME_ROLE = keccak256("SUPPLY_RESUME_ROLE");
    /// @notice Role (timelock) that manages child weights, enable/disable, and stuck-request skips.
    bytes32 public constant ALLOCATION_MANAGER_ROLE = keccak256("ALLOCATION_MANAGER_ROLE");

    uint256 internal constant BPS_DENOMINATOR = 10_000;
    /// @notice Cap on the number of children (they are seeded from constructor immutables).
    uint256 internal constant MAX_CHILDREN = 8;

    // ================================================================================
    // IMMUTABLES
    // ================================================================================

    address public immutable POOL;
    IWstETH public immutable WSTETH;

    /// @dev Child strategy IMPLEMENTATIONS baked into the composite implementation at construction and
    /// wrapped into proxies + initialized by `initialize` (see proxy note). Fixed slots because
    /// immutables cannot be arrays; MAX_CHILDREN caps the count. Weights are packed 16 bits each.
    uint256 internal immutable CHILD_COUNT;
    address internal immutable CI0;
    address internal immutable CI1;
    address internal immutable CI2;
    address internal immutable CI3;
    address internal immutable CI4;
    address internal immutable CI5;
    address internal immutable CI6;
    address internal immutable CI7;
    /// @dev Seed weights, packed little-endian 16 bits per child (child i at bits [16*i, 16*i+16)).
    uint256 internal immutable PACKED_WEIGHTS_SEED;

    // ================================================================================
    // STORAGE
    // ================================================================================

    struct Child {
        address strategy;
        uint16 weightBps;
        bool enabled;
    }

    struct ChildRequest {
        uint8 childIndex;
        bytes32 childRequestId;
        bool settled;
    }

    /// @custom:storage-location erc7201:pool.storage.CompositeStrategy
    struct CompositeStorage {
        Child[] children;
        mapping(bytes32 compositeRequestId => ChildRequest[]) subRequests;
        mapping(bytes32 compositeRequestId => address owner) requestOwner;
        uint256 exitNonce;
    }

    // keccak256(abi.encode(uint256(keccak256("pool.storage.CompositeStrategy")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant COMPOSITE_STORAGE_LOCATION =
        0xec91057d4eb589c077ab4c01b033ec11837c56d8325bab9d56db004f5dfc7b00;

    function _getStorage() internal pure returns (CompositeStorage storage $) {
        assembly {
            $.slot := COMPOSITE_STORAGE_LOCATION
        }
    }

    // ================================================================================
    // ERRORS
    // ================================================================================

    error ZeroArgument(string name);
    error SupplyFailed();
    error TooManyChildren(uint256 count);
    error LengthMismatch();
    error WeightsMustSumToTotal(uint256 sum);
    error DisabledChildHasWeight(uint256 index);
    error ChildIndexOutOfRange(uint256 index);
    error ChildNotEnabled(uint256 index);
    error ChildStillWeighted(uint256 index);
    error PerChildParamsLengthMismatch(uint256 expected, uint256 got);
    error NothingToSupply();
    error ExitRequestNotFound();
    error NotRequestOwner();
    error NoChildValue();
    error NoChildReady();
    error InsufficientWstethToBurn(uint256 shortfall);
    error RequestAlreadySettled();

    // ================================================================================
    // EVENTS
    // ================================================================================

    event ChildAdded(uint256 indexed index, address strategy, uint16 weightBps);
    event WeightsSet(uint16[] weightsBps);
    event ChildEnabledSet(uint256 indexed index, bool enabled);
    event ChildRequestSkipped(bytes32 indexed compositeRequestId, uint256 indexed childIndex);

    // ================================================================================
    // CONSTRUCTOR / INITIALIZER
    // ================================================================================

    /**
     * @param strategyId_ StrategyCallForwarderRegistry salt seed.
     * @param strategyCallForwarderImpl_ Per-user forwarder implementation to clone (forwarder_C).
     * @param pool_ The StvStETHPool this strategy mints against.
     * @param childImpls_ Child strategy implementation addresses (len <= MAX_CHILDREN), wrapped into
     *        proxies by `initialize`.
     * @param weightsBps_ Seed weights per child; must sum to 10_000.
     * @param allowListEnabled_ Whether the composite gates supply on the allowlist.
     */
    constructor(
        bytes32 strategyId_,
        address strategyCallForwarderImpl_,
        address pool_,
        address[] memory childImpls_,
        uint16[] memory weightsBps_,
        bool allowListEnabled_
    ) StrategyCallForwarderRegistry(strategyId_, strategyCallForwarderImpl_) AllowList(allowListEnabled_) {
        if (pool_ == address(0)) revert ZeroArgument("pool");
        if (childImpls_.length == 0) revert ZeroArgument("childImpls");
        if (childImpls_.length > MAX_CHILDREN) revert TooManyChildren(childImpls_.length);
        if (childImpls_.length != weightsBps_.length) revert LengthMismatch();

        POOL = pool_;
        WSTETH = IWstETH(address(StvStETHPool(payable(pool_)).WSTETH()));

        CHILD_COUNT = childImpls_.length;
        CI0 = _at(childImpls_, 0);
        CI1 = _at(childImpls_, 1);
        CI2 = _at(childImpls_, 2);
        CI3 = _at(childImpls_, 3);
        CI4 = _at(childImpls_, 4);
        CI5 = _at(childImpls_, 5);
        CI6 = _at(childImpls_, 6);
        CI7 = _at(childImpls_, 7);

        uint256 packed;
        uint256 sum;
        for (uint256 i = 0; i < weightsBps_.length; ++i) {
            packed |= uint256(weightsBps_[i]) << (16 * i);
            sum += weightsBps_[i];
        }
        if (sum != BPS_DENOMINATOR) revert WeightsMustSumToTotal(sum);
        PACKED_WEIGHTS_SEED = packed;

        _pauseFeature(SUPPLY_FEATURE);

        _disableInitializers();
    }

    function _at(address[] memory arr, uint256 i) private pure returns (address) {
        return i < arr.length ? arr[i] : address(0);
    }

    function _childImpl(uint256 i) private view returns (address) {
        if (i == 0) return CI0;
        if (i == 1) return CI1;
        if (i == 2) return CI2;
        if (i == 3) return CI3;
        if (i == 4) return CI4;
        if (i == 5) return CI5;
        if (i == 6) return CI6;
        return CI7;
    }

    /**
     * @notice Initializes roles, allowlist, pause state, and deploys the child strategy proxies.
     * @dev Re-pauses SUPPLY_FEATURE here (the constructor writes implementation storage, so the proxy
     *      would otherwise ship unpaused). Each child implementation is wrapped in its own
     *      OssifiableProxy (proxy-admin = `admin_`, the timelock) and initialized with the same
     *      (admin, pauser) as the composite, so the timelock can upgrade/resume every child directly.
     * @param admin_ Address receiving DEFAULT_ADMIN_ROLE (the pool's timelock). Also admin of children.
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

        // Deploy the child proxies and seed the registry.
        CompositeStorage storage $ = _getStorage();
        uint256 count = CHILD_COUNT;
        for (uint256 i = 0; i < count; ++i) {
            address impl = _childImpl(i);
            if (impl == address(0)) revert ZeroArgument("childImpl");
            address childProxy = address(
                new OssifiableProxy(impl, admin_, abi.encodeCall(IStrategy.initialize, (admin_, supplyPauser_)))
            );
            uint16 weight = uint16(PACKED_WEIGHTS_SEED >> (16 * i));
            $.children.push(Child({strategy: childProxy, weightBps: weight, enabled: true}));
            emit ChildAdded(i, childProxy, weight);
        }
    }

    // ================================================================================
    // PAUSE / RESUME (composite-level only; children are paused/resumed on the child itself)
    // ================================================================================

    function pauseSupply() external onlyRole(SUPPLY_PAUSE_ROLE) {
        _pauseFeature(SUPPLY_FEATURE);
    }

    function resumeSupply() external onlyRole(SUPPLY_RESUME_ROLE) {
        _resumeFeature(SUPPLY_FEATURE);
    }

    // ================================================================================
    // ALLOCATION MANAGEMENT (admin)
    // ================================================================================

    /**
     * @notice Sets every child's weight. Reweights NEW flow only — existing positions are never moved.
     * @dev Enforces the core invariant: enabled weights sum to 10_000, and a disabled child has weight
     *      0 (so "sum over enabled" == "sum over all"). To disable a weighted child, zero its weight
     *      here first, then call {setChildEnabled}.
     * @param weightsBps Weight per child, indexed by child index; length must equal childCount().
     */
    function setWeights(uint16[] calldata weightsBps) external onlyRole(ALLOCATION_MANAGER_ROLE) {
        CompositeStorage storage $ = _getStorage();
        uint256 n = $.children.length;
        if (weightsBps.length != n) revert LengthMismatch();

        uint256 sum;
        for (uint256 i = 0; i < n; ++i) {
            if (!$.children[i].enabled && weightsBps[i] != 0) revert DisabledChildHasWeight(i);
            $.children[i].weightBps = weightsBps[i];
            sum += weightsBps[i];
        }
        if (sum != BPS_DENOMINATOR) revert WeightsMustSumToTotal(sum);

        emit WeightsSet(weightsBps);
    }

    /**
     * @notice Enables or disables a child. Disabling blocks NEW supply into it but NEVER blocks exits,
     *         burns, or withdrawals from it.
     * @dev A child must have weight 0 before it can be disabled (call {setWeights} first), so the
     *      enabled-weights-sum-to-10_000 invariant is preserved at all times. Re-enabling leaves the
     *      child at weight 0 until {setWeights} gives it flow again.
     */
    function setChildEnabled(uint8 index, bool enabled) external onlyRole(ALLOCATION_MANAGER_ROLE) {
        CompositeStorage storage $ = _getStorage();
        if (index >= $.children.length) revert ChildIndexOutOfRange(index);
        if (!enabled && $.children[index].weightBps != 0) revert ChildStillWeighted(index);
        $.children[index].enabled = enabled;
        emit ChildEnabledSet(index, enabled);
    }

    /**
     * @notice Admin escape hatch: marks a stuck child sub-request settled without calling the child.
     * @dev For the case where a child is permanently broken and its finalize would revert forever,
     *      blocking `settlementStatusOf` from ever reaching complete. Does not move funds; funds for a
     *      genuinely broken child are recovered out-of-band via the child's own admin surface.
     */
    function skipChildRequest(bytes32 compositeRequestId, uint256 childIndexInRequest)
        external
        onlyRole(ALLOCATION_MANAGER_ROLE)
    {
        CompositeStorage storage $ = _getStorage();
        ChildRequest[] storage reqs = $.subRequests[compositeRequestId];
        if (childIndexInRequest >= reqs.length) revert ChildIndexOutOfRange(childIndexInRequest);
        ChildRequest storage req = reqs[childIndexInRequest];
        if (req.settled) revert RequestAlreadySettled();
        req.settled = true;
        emit ChildRequestSkipped(compositeRequestId, req.childIndex);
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
     * @notice Splits a supply across enabled children by weight.
     * @dev The composite performs the ETH-deposit leg itself (constraint 7) and calls each child's
     *      supply with `msg.value == 0`. `wstethToMint` (and `msg.value`) are split by each enabled
     *      child's weight; the last enabled child absorbs the rounding remainder so no dust is lost.
     * @param referral Referral passed through to the pool and children.
     * @param wstethToMint Total wstETH to mint and deploy across children (must be > 0).
     * @param params abi.encode(bytes[] perChildParams) — ONE opaque blob per ENABLED child, in child
     *        order. Children have incompatible param encodings, so the caller supplies them; the
     *        composite passes them through unchanged.
     * @return stv Total stv minted from the ETH deposit legs.
     */
    function supply(address referral, uint256 wstethToMint, bytes calldata params)
        external
        payable
        returns (uint256 stv)
    {
        if (msg.value == 0) revert ZeroArgument("msg.value");
        if (wstethToMint == 0) revert ZeroArgument("wstethToMint");

        address user = _msgSender();
        if (!previewSupply(user)) revert SupplyFailed();

        bytes[] memory perChildParams = abi.decode(params, (bytes[]));

        CompositeStorage storage $ = _getStorage();
        uint256 n = $.children.length;
        uint256 enabledCount = _enabledCount($);
        if (perChildParams.length != enabledCount) {
            revert PerChildParamsLengthMismatch(enabledCount, perChildParams.length);
        }

        IStrategyCallForwarder fwdC = _getOrCreateCallForwarder(user);

        uint256 ethRemaining = msg.value;
        uint256 wstethRemaining = wstethToMint;
        uint256 seen; // count of enabled children processed so far

        for (uint256 i = 0; i < n; ++i) {
            Child storage child = $.children[i];
            if (!child.enabled) continue;

            bool isLast = (seen + 1 == enabledCount);
            uint256 ethSlice = isLast ? ethRemaining : (msg.value * child.weightBps) / BPS_DENOMINATOR;
            uint256 wstethSlice = isLast ? wstethRemaining : (wstethToMint * child.weightBps) / BPS_DENOMINATOR;
            ethRemaining -= ethSlice;
            wstethRemaining -= wstethSlice;

            if (ethSlice == 0 || wstethSlice == 0) revert NothingToSupply();

            address fwdA = _childForwarder(child.strategy, address(fwdC));

            // ETH-deposit leg: msg.sender is the allowlisted composite; stv lands at the child forwarder.
            stv += StvStETHPool(payable(POOL)).depositETH{value: ethSlice}(fwdA, referral);

            // Mint + venue-supply leg: run as forwarder_C so the child sees a normal _msgSender().
            fwdC.doCall(child.strategy, abi.encodeCall(IStrategy.supply, (referral, wstethSlice, perChildParams[seen])));

            unchecked {
                ++seen;
            }
        }

        emit StrategySupplied(user, referral, msg.value, stv, wstethToMint, params);
    }

    // ================================================================================
    // EXIT PATH
    // ================================================================================

    /**
     * @notice Requests an exit of `_wsteth` total, split pro-rata across children by CURRENT value.
     * @dev Exits are drawn from ALL children with a live balance — disabled children included (a
     *      disabled child still lets you exit). The fan-out is best-effort: a child whose exit reverts
     *      (paused/broken) is skipped so it cannot block exits from the others; its value simply is not
     *      withdrawn this round and can be re-requested once it recovers. In Milestone 1 every child is
     *      synchronous, so each recorded sub-request is already settled at the venue.
     * @param _wsteth Total wstETH to exit across children.
     * @param _params abi.encode(bytes[] perChildExitParams) matching child order, or empty to pass
     *        empty params to each child.
     * @return compositeRequestId Aggregate request id; pass to {finalizeRequestExit}.
     */
    function requestExitByWsteth(uint256 _wsteth, bytes calldata _params)
        external
        returns (bytes32 compositeRequestId)
    {
        if (_wsteth == 0) revert ZeroArgument("_wsteth");

        address user = _msgSender();
        CompositeStorage storage $ = _getStorage();
        IStrategyCallForwarder fwdC = _getOrCreateCallForwarder(user);

        uint256 n = $.children.length;
        bool useParams = _params.length != 0;
        bytes[] memory perChildParams;
        if (useParams) {
            perChildParams = abi.decode(_params, (bytes[]));
            if (perChildParams.length != n) revert LengthMismatch();
        }

        // Snapshot per-child value and total.
        uint256[] memory bal = new uint256[](n);
        uint256 total;
        for (uint256 i = 0; i < n; ++i) {
            bal[i] = IStrategy($.children[i].strategy).wstethOf(address(fwdC));
            total += bal[i];
        }
        if (total == 0) revert NoChildValue();

        compositeRequestId = keccak256(abi.encode(user, _wsteth, $.exitNonce++, block.timestamp));
        $.requestOwner[compositeRequestId] = user;
        ChildRequest[] storage reqs = $.subRequests[compositeRequestId];

        uint256 remaining = _wsteth;
        uint256 lastWithValue = _lastIndexWithValue(bal);
        for (uint256 i = 0; i < n; ++i) {
            if (bal[i] == 0) continue;

            uint256 share = (i == lastWithValue) ? remaining : (_wsteth * bal[i]) / total;
            if (share > bal[i]) share = bal[i];
            if (share == 0) continue;
            remaining -= share;

            bytes memory childParams = useParams ? perChildParams[i] : bytes("");
            // Best-effort: a reverting child must not block the others.
            try fwdC.doCall(
                $.children[i].strategy, abi.encodeCall(IStrategy.requestExitByWsteth, (share, childParams))
            ) returns (
                bytes memory ret
            ) {
                bytes32 childRequestId = abi.decode(ret, (bytes32));
                reqs.push(ChildRequest({childIndex: uint8(i), childRequestId: childRequestId, settled: false}));
            } catch {
                // Child skipped; remaining already decremented cannot double-draw next iteration since
                // shares are computed from the original snapshot. Re-add so a later child can absorb it.
                remaining += share;
            }
        }

        if (reqs.length == 0) revert NoChildValue();

        emit StrategyExitRequested(user, compositeRequestId, _wsteth, _params);
    }

    /**
     * @notice Finalizes an aggregate exit by settling every ready child sub-request.
     * @dev Idempotent per child (already-settled sub-requests are skipped) and best-effort (a child
     *      whose finalize reverts does not block the others). Reverts only if NO sub-request is ready
     *      and settleable this call.
     */
    function finalizeRequestExit(bytes32 compositeRequestId) external {
        CompositeStorage storage $ = _getStorage();
        address owner = $.requestOwner[compositeRequestId];
        if (owner == address(0)) revert ExitRequestNotFound();
        if (owner != _msgSender()) revert NotRequestOwner();

        IStrategyCallForwarder fwdC = _getOrCreateCallForwarder(owner);
        ChildRequest[] storage reqs = $.subRequests[compositeRequestId];

        bool anySettled;
        for (uint256 i = 0; i < reqs.length; ++i) {
            ChildRequest storage req = reqs[i];
            if (req.settled) continue;

            address childStrategy = $.children[req.childIndex].strategy;
            if (!ICompositeChild(childStrategy).isClaimable(req.childRequestId)) continue;

            try fwdC.doCall(childStrategy, abi.encodeCall(IStrategy.finalizeRequestExit, (req.childRequestId))) {
                req.settled = true;
                anySettled = true;
            } catch {
                // leave unsettled; a later call (or skipChildRequest) can settle it.
            }
        }

        if (!anySettled) revert NoChildReady();

        emit StrategyExitFinalized(owner, compositeRequestId, 0);
    }

    /**
     * @notice Burns raw wstETH held across child forwarders to reduce the user's minted-stETH debt.
     * @dev Fans out pro-rata by each child forwarder's RAW wstETH balance (i.e. wstETH already
     *      withdrawn from venues by a prior exit, sitting idle at the forwarder). Reverts if the total
     *      raw wstETH across children is less than `_wstethToBurn`.
     */
    function burnWsteth(uint256 _wstethToBurn) external {
        if (_wstethToBurn == 0) revert ZeroArgument("_wstethToBurn");

        address user = _msgSender();
        CompositeStorage storage $ = _getStorage();
        IStrategyCallForwarder fwdC = _getOrCreateCallForwarder(user);

        uint256 n = $.children.length;
        uint256[] memory raw = new uint256[](n);
        uint256 total;
        for (uint256 i = 0; i < n; ++i) {
            raw[i] = IERC20(address(WSTETH)).balanceOf(_childForwarder($.children[i].strategy, address(fwdC)));
            total += raw[i];
        }
        if (total < _wstethToBurn) revert InsufficientWstethToBurn(_wstethToBurn - total);

        uint256 remaining = _wstethToBurn;
        uint256 lastWithValue = _lastIndexWithValue(raw);
        for (uint256 i = 0; i < n && remaining > 0; ++i) {
            if (raw[i] == 0) continue;
            uint256 draw = (i == lastWithValue) ? remaining : (_wstethToBurn * raw[i]) / total;
            if (draw > raw[i]) draw = raw[i];
            if (draw > remaining) draw = remaining;
            if (draw == 0) continue;
            remaining -= draw;
            fwdC.doCall($.children[i].strategy, abi.encodeCall(IStrategy.burnWsteth, (draw)));
        }
    }

    /**
     * @notice Fans a pool WithdrawalQueue request across children pro-rata by each forwarder's stv.
     * @dev `_recipient` (the real user) receives the proceeds from every child's request directly.
     *      Because the fan-out produces one WithdrawalQueue id per child, this returns the LAST id; the
     *      full set is observable via each child's emitted events. `_stethSharesToRebalance` is split
     *      pro-rata alongside the stv.
     */
    function requestWithdrawalFromPool(address _recipient, uint256 _stvToWithdraw, uint256 _stethSharesToRebalance)
        external
        returns (uint256 requestId)
    {
        if (_stvToWithdraw == 0) revert ZeroArgument("_stvToWithdraw");

        address user = _msgSender();
        CompositeStorage storage $ = _getStorage();
        IStrategyCallForwarder fwdC = _getOrCreateCallForwarder(user);

        uint256 n = $.children.length;
        uint256[] memory stv = new uint256[](n);
        uint256 total;
        for (uint256 i = 0; i < n; ++i) {
            stv[i] = StvStETHPool(payable(POOL)).balanceOf(_childForwarder($.children[i].strategy, address(fwdC)));
            total += stv[i];
        }
        if (total == 0) revert NoChildValue();

        uint256 remainingStv = _stvToWithdraw;
        uint256 remainingSteth = _stethSharesToRebalance;
        uint256 lastWithValue = _lastIndexWithValue(stv);
        for (uint256 i = 0; i < n && remainingStv > 0; ++i) {
            if (stv[i] == 0) continue;
            bool isLast = (i == lastWithValue);
            uint256 stvDraw = isLast ? remainingStv : (_stvToWithdraw * stv[i]) / total;
            if (stvDraw > stv[i]) stvDraw = stv[i];
            if (stvDraw > remainingStv) stvDraw = remainingStv;
            if (stvDraw == 0) continue;
            uint256 stethDraw = isLast ? remainingSteth : (_stethSharesToRebalance * stv[i]) / total;
            if (stethDraw > remainingSteth) stethDraw = remainingSteth;
            remainingStv -= stvDraw;
            remainingSteth -= stethDraw;

            bytes memory ret = fwdC.doCall(
                $.children[i].strategy,
                abi.encodeCall(IStrategy.requestWithdrawalFromPool, (_recipient, stvDraw, stethDraw))
            );
            requestId = abi.decode(ret, (uint256));
        }
    }

    // ================================================================================
    // VIEWS
    // ================================================================================

    /// @notice Total live wstETH the user holds summed across all children. Can DECREASE (see @dev).
    function wstethOf(address user) external view returns (uint256 sum) {
        CompositeStorage storage $ = _getStorage();
        address fwdC = address(getStrategyCallForwarderAddress(user));
        uint256 n = $.children.length;
        for (uint256 i = 0; i < n; ++i) {
            sum += IStrategy($.children[i].strategy).wstethOf(fwdC);
        }
    }

    function stvOf(address user) external view returns (uint256 sum) {
        CompositeStorage storage $ = _getStorage();
        address fwdC = address(getStrategyCallForwarderAddress(user));
        uint256 n = $.children.length;
        for (uint256 i = 0; i < n; ++i) {
            sum += IStrategy($.children[i].strategy).stvOf(fwdC);
        }
    }

    function mintedStethSharesOf(address user) external view returns (uint256 sum) {
        CompositeStorage storage $ = _getStorage();
        address fwdC = address(getStrategyCallForwarderAddress(user));
        uint256 n = $.children.length;
        for (uint256 i = 0; i < n; ++i) {
            sum += IStrategy($.children[i].strategy).mintedStethSharesOf(fwdC);
        }
    }

    /// @notice Sum of per-child remaining minting capacity, allocating `ethToFund` by enabled weight.
    /// @dev Capacity is linear in assets (StvStETHPool), so this equals a single account's capacity for
    ///      the same total up to per-forwarder rounding-down dust — see the fragmentation note in the
    ///      proposal. A disabled child receives no ethToFund allocation.
    function remainingMintingCapacitySharesOf(address user, uint256 ethToFund) external view returns (uint256 sum) {
        CompositeStorage storage $ = _getStorage();
        address fwdC = address(getStrategyCallForwarderAddress(user));
        uint256 n = $.children.length;
        for (uint256 i = 0; i < n; ++i) {
            Child storage child = $.children[i];
            if (!child.enabled) continue;
            uint256 ethSlice = (ethToFund * child.weightBps) / BPS_DENOMINATOR;
            sum += IStrategy(child.strategy).remainingMintingCapacitySharesOf(fwdC, ethSlice);
        }
    }

    /// @notice Settlement progress of an aggregate exit request: (settled sub-requests, total).
    function settlementStatusOf(bytes32 compositeRequestId) external view returns (uint256 settled, uint256 total) {
        ChildRequest[] storage reqs = _getStorage().subRequests[compositeRequestId];
        total = reqs.length;
        for (uint256 i = 0; i < total; ++i) {
            if (reqs[i].settled) ++settled;
        }
    }

    /// @notice Number of children.
    function childCount() external view returns (uint256) {
        return _getStorage().children.length;
    }

    /// @notice Returns a child's (strategy address, weightBps, enabled).
    function childAt(uint256 index) external view returns (address strategy, uint16 weightBps, bool enabled) {
        CompositeStorage storage $ = _getStorage();
        if (index >= $.children.length) revert ChildIndexOutOfRange(index);
        Child storage child = $.children[index];
        return (child.strategy, child.weightBps, child.enabled);
    }

    /// @notice Current weight of every child, indexed by child index.
    function weightsOf() external view returns (uint16[] memory weights) {
        CompositeStorage storage $ = _getStorage();
        uint256 n = $.children.length;
        weights = new uint16[](n);
        for (uint256 i = 0; i < n; ++i) {
            weights[i] = $.children[i].weightBps;
        }
    }

    /// @notice The per-user child forwarder address for a given (child index, user). Useful to tests
    ///         and front-ends inspecting the two-level custody chain.
    function childForwarderOf(uint256 index, address user) external view returns (address) {
        CompositeStorage storage $ = _getStorage();
        if (index >= $.children.length) revert ChildIndexOutOfRange(index);
        address fwdC = address(getStrategyCallForwarderAddress(user));
        return _childForwarder($.children[index].strategy, fwdC);
    }

    // ================================================================================
    // INTERNAL HELPERS
    // ================================================================================

    /// @dev The child's per-user forwarder keyed on forwarder_C (predicted, no deployment).
    function _childForwarder(address childStrategy, address fwdC) internal view returns (address) {
        return address(StrategyCallForwarderRegistry(childStrategy).getStrategyCallForwarderAddress(fwdC));
    }

    function _enabledCount(CompositeStorage storage $) internal view returns (uint256 c) {
        uint256 n = $.children.length;
        for (uint256 i = 0; i < n; ++i) {
            if ($.children[i].enabled) ++c;
        }
    }

    /// @dev Index of the last element with a non-zero value (assumes at least one is non-zero).
    function _lastIndexWithValue(uint256[] memory values) internal pure returns (uint256 last) {
        for (uint256 i = 0; i < values.length; ++i) {
            if (values[i] != 0) last = i;
        }
    }
}
