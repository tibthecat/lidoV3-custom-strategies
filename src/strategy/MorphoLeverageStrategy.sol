// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {AllowList} from "src/AllowList.sol";
import {StvStETHPool} from "src/StvStETHPool.sol";
import {WithdrawalQueue} from "src/WithdrawalQueue.sol";

import {IStrategy} from "src/interfaces/IStrategy.sol";
import {IStrategyCallForwarder} from "src/interfaces/IStrategyCallForwarder.sol";
import {ISwapAdapter} from "src/interfaces/ISwapAdapter.sol";
import {IWstETH} from "src/interfaces/core/IWstETH.sol";
import {IMorpho, Id, MarketParams, Position} from "src/interfaces/morpho/IMorpho.sol";

import {StrategyCallForwarderRegistry} from "src/strategy/StrategyCallForwarderRegistry.sol";
import {FeaturePausable} from "src/utils/FeaturePausable.sol";

/**
 * @title MorphoLeverageStrategy
 * @notice Opens a leveraged wstETH position against a single immutable Morpho Blue market in one
 * transaction, at any target leverage, without iterative looping. It reuses AaveLeverageStrategy's
 * design wholesale and swaps only the lending backend (Morpho instead of Aave v3). Building leverage
 * mints wstETH natively through the pool and supplies it as Morpho collateral, borrowing WETH
 * against the enlarged position inside Morpho's supplyCollateral callback to fund the collateral it
 * promised; unwinding repays debt and swaps part of the collateral back to WETH via a pluggable
 * ISwapAdapter inside Morpho's repay callback.
 *
 * MILESTONE STATUS: this file currently ships the supply-only surface (mint + supplyCollateral +
 * synchronous exit), the independently-useful base position. The leveraged build/unwind callbacks
 * are added in a second milestone; the header below documents the full intended design so reviewers
 * of the base contract already have the leverage rationale in view.
 *
 * @dev Deliberate design choices, carried forward from AaveLeverageStrategy and adapted to Morpho:
 *
 * 0. BUILD MINTS NATIVELY; ONLY UNWIND SWAPS. Building leverage stakes flash-funded ETH through the
 *    pool's own depositETH()/mintWsteth() rather than buying wstETH on a DEX. Buying on a DEX would
 *    source wstETH from existing supply — contributing nothing to the node operator's actual stake,
 *    which defeats the point of routing TVL through this vault — while paying avoidable fees and
 *    depending on external liquidity depth. Minting reuses exactly the primitives plain supply()
 *    already relies on. The unwind leg cannot use the same trick: converting wstETH back to spendable
 *    ETH requires Lido's asynchronous withdrawal queue, which cannot settle inside one transaction,
 *    so a market swap is the only way to obtain WETH atomically when unwinding. This asymmetry is
 *    inherent to leveraged liquid-staking, not a shortcut. Do not "simplify" the build into a swap.
 *
 * 1. NO ON-CHAIN PRICE ORACLE IN THE AUTHORITATIVE PATH. Every sizing input (how much WETH to
 *    borrow, how much wstETH to mint against it, how much collateral to swap back) is caller-supplied
 *    — from a keeper/front-end with a live view of price and pool minting capacity — never derived
 *    on-chain from a feed this contract trusts. The on-chain safety nets are the pool's own
 *    minting-capacity cap (build), the swap adapter's slippage floor (unwind), and caller-supplied
 *    raw-amount post-conditions (minCollateralAfter / maxDebtAfter) asserted after every
 *    leverage-changing call. healthFactorOf() DOES read the market oracle, but it is a UI-only,
 *    non-authoritative view and is never on the correctness path. Callers that get their off-chain
 *    numbers wrong see a revert, not a silently bad position.
 *
 * 2. SINGLE-TRANSACTION CALLBACK LEVERAGE, NOT ITERATIVE LOOPING. Target exposure is reached in one
 *    Morpho callback round trip rather than repeated supply/borrow/mint transactions — cheaper, and
 *    it never leaves the position in intermediate, individually-suboptimal states.
 *
 * 3. THE STRATEGY IS THE CALLBACK RECEIVER, AND AUTHORIZATION IS A SINGLE LAZY setAuthorization.
 *    Morpho invokes its callbacks on msg.sender and pulls collateral from msg.sender, and
 *    StrategyCallForwarder (the per-user custody proxy used everywhere else) has no callback hooks.
 *    So for the leveraged legs THIS contract is the caller/receiver, and it borrows/withdraws
 *    `onBehalf` the forwarder after the forwarder authorizes it once via
 *    morpho.setAuthorization(strategy, true) — granted lazily on the forwarder's first leveraged
 *    supply. Unlike Aave's per-debt-token credit delegation, one Morpho authorization covers borrow
 *    and withdraw uniformly; repay needs no authorization at all, so the unwind's repay leg needs no
 *    grant.
 *
 *    CUSTODY CAVEAT (consequence of 3). Because the strategy is msg.sender for the leveraged legs,
 *    wstETH and WETH transit THIS contract mid-transaction rather than staying in the forwarder,
 *    even though the Morpho position is credited to onBehalf = forwarder. This is a real, transient
 *    deviation from the codebase's "custody never leaves the forwarder" invariant — the same
 *    deviation AaveLeverageStrategy makes by being the flash-loan receiver. Every state-changing
 *    call therefore asserts/sweeps so that NO wstETH or WETH is left on the strategy when it returns.
 *    (The supply-only and synchronous-exit paths in this milestone keep custody in the forwarder
 *    entirely — the forwarder itself calls supplyCollateral/withdrawCollateral — so the caveat only
 *    bites once the leverage callbacks land.)
 *
 * 4. THIS IS AN ENTRY-TIME RISK GATE ONLY. There is no leverage-multiple cap beyond what the pool's
 *    reserve ratio already implies (max native leverage = 1/reserveRatio), no automated
 *    deleveraging / liquidation-protection keeper, and no health monitoring over time. Liquidation
 *    risk from a wstETH/ETH depeg or a Morpho WETH-liquidity crunch is real and NOT mitigated by this
 *    contract. A deleverage keeper and off-chain health monitoring are REQUIRED before mainnet and
 *    are explicitly out of scope here. Note also the carry can be negative (as of April 2026 wstETH
 *    staked ~3.8% against ~5.5% borrow), and leverage multiplies a spread that is not reliably
 *    positive — a product concern, not something this contract judges.
 */
contract MorphoLeverageStrategy is IStrategy, AllowList, FeaturePausable, StrategyCallForwarderRegistry {
    using SafeERC20 for IERC20;

    // ================================================================================
    // CONSTANTS / ROLES
    // ================================================================================

    bytes32 public constant SUPPLY_FEATURE = keccak256("SUPPLY_FEATURE");
    bytes32 public constant SUPPLY_PAUSE_ROLE = keccak256("SUPPLY_PAUSE_ROLE");
    bytes32 public constant SUPPLY_RESUME_ROLE = keccak256("SUPPLY_RESUME_ROLE");

    // ================================================================================
    // IMMUTABLES
    // ================================================================================

    address public immutable POOL;
    IWstETH public immutable WSTETH;

    IMorpho public immutable MORPHO;
    IERC20 public immutable WETH;
    ISwapAdapter public immutable SWAP_ADAPTER;

    /// @dev 1e18-scaled floor for the UI-only health view and the leverage post-conditions' margin.
    /// Must sit with real margin above the market's liquidation threshold to absorb price movement
    /// between a caller's off-chain quote and execution.
    uint256 public immutable MIN_HEALTH_FACTOR_WAD;

    /// @dev The market this deployment is pinned to. A Morpho market is an immutable
    /// (loan, collateral, oracle, irm, lltv) tuple that governance cannot change, so these are stored
    /// as immutables and rebuilt into a struct in memory by _marketParams(). MARKET_ID is the
    /// keccak256(abi.encode(params)) Morpho itself keys positions by. If a better market launches,
    /// redeploy — there is deliberately no admin-settable market.
    address public immutable MARKET_LOAN_TOKEN;
    address public immutable MARKET_COLLATERAL_TOKEN;
    address public immutable MARKET_ORACLE;
    address public immutable MARKET_IRM;
    uint256 public immutable MARKET_LLTV;
    Id public immutable MARKET_ID;

    // ================================================================================
    // STORAGE
    // ================================================================================

    struct ExitRequest {
        address user;
        uint256 wsteth;
        bool finalized;
    }

    /// @custom:storage-location erc7201:pool.storage.MorphoLeverageStrategy
    struct MorphoLeverageStrategyStorage {
        mapping(bytes32 requestId => ExitRequest request) exitRequests;
        mapping(address user => uint256 nonce) exitNonce;
        bool reentrancyLocked;
    }

    // keccak256(abi.encode(uint256(keccak256("pool.storage.MorphoLeverageStrategy")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant MORPHO_LEVERAGE_STRATEGY_STORAGE_LOCATION =
        0xc27c188d91a7b57bfc0f3a8d6794d06ad61b80ea764d4921be4d04d0eb025300;

    function _getStorage() internal pure returns (MorphoLeverageStrategyStorage storage $) {
        assembly {
            $.slot := MORPHO_LEVERAGE_STRATEGY_STORAGE_LOCATION
        }
    }

    // ================================================================================
    // ERRORS
    // ================================================================================

    error ZeroArgument(string name);
    error SupplyFailed();
    error MarketTokenMismatch(string name);
    error ExitRequestNotFound(bytes32 requestId);
    error NotExitRequestOwner(bytes32 requestId, address caller);
    error ExitRequestAlreadyFinalized(bytes32 requestId);
    error Reentrant();

    // ================================================================================
    // MODIFIERS
    // ================================================================================

    modifier nonReentrant() {
        MorphoLeverageStrategyStorage storage $ = _getStorage();
        if ($.reentrancyLocked) revert Reentrant();
        $.reentrancyLocked = true;
        _;
        $.reentrancyLocked = false;
    }

    // ================================================================================
    // CONSTRUCTOR / INITIALIZER
    // ================================================================================

    struct MorphoLeverageConfig {
        bytes32 strategyId;
        address strategyCallForwarderImpl;
        address pool;
        address morpho;
        address weth;
        ISwapAdapter swapAdapter;
        uint256 minHealthFactorWad;
        address marketLoanToken;
        address marketCollateralToken;
        address marketOracle;
        address marketIrm;
        uint256 marketLltv;
        bool allowListEnabled;
    }

    constructor(MorphoLeverageConfig memory cfg)
        StrategyCallForwarderRegistry(cfg.strategyId, cfg.strategyCallForwarderImpl)
        AllowList(cfg.allowListEnabled)
    {
        if (cfg.pool == address(0)) revert ZeroArgument("pool");
        if (cfg.morpho == address(0)) revert ZeroArgument("morpho");
        if (cfg.weth == address(0)) revert ZeroArgument("weth");
        if (address(cfg.swapAdapter) == address(0)) revert ZeroArgument("swapAdapter");
        if (cfg.minHealthFactorWad <= 1e18) revert ZeroArgument("minHealthFactorWad");
        if (cfg.marketOracle == address(0)) revert ZeroArgument("marketOracle");
        if (cfg.marketIrm == address(0)) revert ZeroArgument("marketIrm");
        if (cfg.marketLltv == 0) revert ZeroArgument("marketLltv");

        POOL = cfg.pool;
        address wsteth = address(StvStETHPool(payable(cfg.pool)).WSTETH());
        WSTETH = IWstETH(wsteth);

        MORPHO = IMorpho(cfg.morpho);
        WETH = IERC20(cfg.weth);
        SWAP_ADAPTER = cfg.swapAdapter;
        MIN_HEALTH_FACTOR_WAD = cfg.minHealthFactorWad;

        // The market's loan token must be WETH and its collateral token must be the pool's wstETH,
        // or the whole borrow-WETH-against-wstETH mechanism is wired to the wrong assets.
        if (cfg.marketLoanToken != cfg.weth) revert MarketTokenMismatch("marketLoanToken");
        if (cfg.marketCollateralToken != wsteth) revert MarketTokenMismatch("marketCollateralToken");

        MARKET_LOAN_TOKEN = cfg.marketLoanToken;
        MARKET_COLLATERAL_TOKEN = cfg.marketCollateralToken;
        MARKET_ORACLE = cfg.marketOracle;
        MARKET_IRM = cfg.marketIrm;
        MARKET_LLTV = cfg.marketLltv;
        MARKET_ID = Id.wrap(
            keccak256(
                abi.encode(
                    MarketParams({
                        loanToken: cfg.marketLoanToken,
                        collateralToken: cfg.marketCollateralToken,
                        oracle: cfg.marketOracle,
                        irm: cfg.marketIrm,
                        lltv: cfg.marketLltv
                    })
                )
            )
        );

        _disableInitializers();
    }

    /**
     * @notice Initializes roles and pauses the strategy. Called once by Factory via the proxy.
     * @dev Pausing happens HERE, not in the constructor. A constructor runs in the implementation's
     * storage context, so a constructor-time _pauseFeature would pause only the implementation and
     * leave the proxy — the contract users actually call — unpaused. initialize() runs through the
     * proxy via delegatecall, so this write lands in proxy storage and the strategy genuinely ships
     * paused. Nothing in src/ grants SUPPLY_RESUME_ROLE: the timelock (DEFAULT_ADMIN_ROLE) must
     * grant the resume role and call resumeSupply() to go live.
     * @param admin_ Address receiving DEFAULT_ADMIN_ROLE (the pool's timelock).
     * @param supplyPauser_ Optional address receiving SUPPLY_PAUSE_ROLE (0x0 for none).
     */
    function initialize(address admin_, address supplyPauser_) external initializer {
        if (admin_ == address(0)) revert ZeroArgument("_admin");

        _grantRole(DEFAULT_ADMIN_ROLE, admin_);
        if (address(0) != supplyPauser_) {
            _grantRole(SUPPLY_PAUSE_ROLE, supplyPauser_);
        }

        _initializeAllowList(admin_);
        __AccessControlEnumerable_init();

        _pauseFeature(SUPPLY_FEATURE);
    }

    // =================================================================================
    // PAUSE / RESUME
    // =================================================================================

    function pauseSupply() external onlyRole(SUPPLY_PAUSE_ROLE) {
        _pauseFeature(SUPPLY_FEATURE);
    }

    function resumeSupply() external onlyRole(SUPPLY_RESUME_ROLE) {
        _resumeFeature(SUPPLY_FEATURE);
    }

    // =================================================================================
    // SUPPLY
    // =================================================================================

    /// @notice Preview whether a supply call would currently succeed (pause + allowlist state).
    function previewSupply(address msgSender) public view returns (bool success) {
        if (isFeaturePaused(SUPPLY_FEATURE)) return false;
        if (ALLOW_LIST_ENABLED && !isAllowListed(msgSender)) return false;
        return true;
    }

    /**
     * @notice Mints `wstethToMint` of wstETH through the pool and supplies it as collateral into the
     * pinned Morpho market, held under the caller's forwarder. Supply-only in this milestone: the
     * forwarder itself is msg.sender to Morpho (empty callback data), so the wstETH is pulled
     * straight from the forwarder and custody never leaves it.
     * @param referral Referral forwarded to the pool's ETH deposit.
     * @param wstethToMint wstETH to mint and supply as collateral (reverts in the pool if it exceeds
     * the forwarder's remaining minting capacity).
     * @param params Unused in the supply-only milestone (reserved for the leveraged build path).
     * @return stv stv minted if ETH was supplied (0 if msg.value == 0).
     */
    function supply(address referral, uint256 wstethToMint, bytes calldata params)
        external
        payable
        nonReentrant
        returns (uint256 stv)
    {
        if (msg.value == 0 && wstethToMint == 0) revert ZeroArgument("msg.value and wstethToMint");

        address user = _msgSender();
        if (!previewSupply(user)) revert SupplyFailed();

        IStrategyCallForwarder fwd = _getOrCreateCallForwarder(user);

        if (msg.value > 0) {
            stv = StvStETHPool(payable(POOL)).depositETH{value: msg.value}(address(fwd), referral);
        }

        if (wstethToMint > 0) {
            fwd.doCall(POOL, abi.encodeWithSelector(StvStETHPool.mintWsteth.selector, wstethToMint));
            fwd.doCall(address(WSTETH), abi.encodeWithSelector(WSTETH.approve.selector, address(MORPHO), wstethToMint));
            fwd.doCall(
                address(MORPHO),
                abi.encodeWithSelector(
                    IMorpho.supplyCollateral.selector, _marketParams(), wstethToMint, address(fwd), bytes("")
                )
            );
        }

        emit StrategySupplied(user, referral, msg.value, stv, wstethToMint, params);
    }

    // =================================================================================
    // EXIT
    // =================================================================================

    /**
     * @notice Withdraws `_wsteth` of collateral from Morpho back to the caller's forwarder as raw
     * wstETH, and records a request finalizeRequestExit can complete. Synchronous in this milestone:
     * the forwarder withdraws its own collateral (msg.sender == onBehalf == forwarder), so no
     * authorization is needed and the real settlement happens here, not in finalize. Morpho reverts
     * if the withdrawal would leave the position unhealthy, so an over-large `_wsteth` on a
     * still-levered position fails safely.
     * @param _wsteth Collateral wstETH to withdraw from Morpho.
     * @param _params Opaque data forwarded to the StrategyExitRequested event (reserved for the
     * leveraged unwind path).
     * @return requestId Locally-generated request id.
     */
    function requestExitByWsteth(uint256 _wsteth, bytes calldata _params)
        external
        nonReentrant
        returns (bytes32 requestId)
    {
        if (_wsteth == 0) revert ZeroArgument("_wsteth");

        address user = _msgSender();
        IStrategyCallForwarder fwd = _getOrCreateCallForwarder(user);
        address forwarder = address(fwd);

        fwd.doCall(
            address(MORPHO),
            abi.encodeWithSelector(IMorpho.withdrawCollateral.selector, _marketParams(), _wsteth, forwarder, forwarder)
        );

        MorphoLeverageStrategyStorage storage $ = _getStorage();
        uint256 nonce = $.exitNonce[user]++;
        requestId = keccak256(abi.encode(user, _wsteth, nonce, block.timestamp));
        $.exitRequests[requestId] = ExitRequest({user: user, wsteth: _wsteth, finalized: false});

        emit StrategyExitRequested(user, requestId, _wsteth, _params);
    }

    /// @notice Completes a previously requested exit. Idempotency-checked bookkeeping only — the
    /// Morpho withdrawal already happened in requestExitByWsteth (Morpho collateral withdrawal is
    /// synchronous). Kept so callers driving multiple strategy types through IStrategy don't have to
    /// special-case synchronous settlement.
    function finalizeRequestExit(bytes32 requestId) external {
        MorphoLeverageStrategyStorage storage $ = _getStorage();
        ExitRequest storage request = $.exitRequests[requestId];

        address user = _msgSender();
        if (request.user == address(0)) revert ExitRequestNotFound(requestId);
        if (request.user != user) revert NotExitRequestOwner(requestId, user);
        if (request.finalized) revert ExitRequestAlreadyFinalized(requestId);

        request.finalized = true;

        emit StrategyExitFinalized(user, requestId, request.wsteth);
    }

    /// @notice Burns wstETH held at the caller's forwarder to reduce the pool-level minted-stETH-share
    /// debt. Expects the forwarder to already hold raw wstETH (e.g. from a prior requestExitByWsteth).
    function burnWsteth(uint256 _wstethToBurn) external {
        if (_wstethToBurn == 0) revert ZeroArgument("_wstethToBurn");

        IStrategyCallForwarder fwd = _getOrCreateCallForwarder(_msgSender());
        fwd.doCall(address(WSTETH), abi.encodeWithSelector(WSTETH.approve.selector, POOL, _wstethToBurn));
        fwd.doCall(POOL, abi.encodeWithSelector(StvStETHPool.burnWsteth.selector, _wstethToBurn));
    }

    // =================================================================================
    // REQUEST WITHDRAWAL FROM POOL
    // =================================================================================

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

    // =================================================================================
    // VIEWS
    // =================================================================================

    /// @notice Live Morpho collateral balance of the user's forwarder. Unlike an Aave aToken, Morpho
    /// collateral is a raw balance that does not rebase with interest — it moves only on
    /// supply/withdraw — so this reflects exactly what was supplied minus what was withdrawn.
    function wstethOf(address _user) external view returns (uint256) {
        Position memory p = MORPHO.position(MARKET_ID, address(getStrategyCallForwarderAddress(_user)));
        return uint256(p.collateral);
    }

    function stvOf(address _user) external view returns (uint256 stv) {
        stv = StvStETHPool(payable(POOL)).balanceOf(address(getStrategyCallForwarderAddress(_user)));
    }

    function mintedStethSharesOf(address _user) external view returns (uint256 mintedStethShares) {
        mintedStethShares =
            StvStETHPool(payable(POOL)).mintedStethSharesOf(address(getStrategyCallForwarderAddress(_user)));
    }

    function remainingMintingCapacitySharesOf(address _user, uint256 _ethToFund)
        external
        view
        returns (uint256 stethShares)
    {
        stethShares = StvStETHPool(payable(POOL))
            .remainingMintingCapacitySharesOf(address(getStrategyCallForwarderAddress(_user)), _ethToFund);
    }

    // =================================================================================
    // INTERNAL
    // =================================================================================

    /// @dev Rebuilds the immutable market tuple in memory (a struct cannot be `immutable`).
    function _marketParams() internal view returns (MarketParams memory) {
        return MarketParams({
            loanToken: MARKET_LOAN_TOKEN,
            collateralToken: MARKET_COLLATERAL_TOKEN,
            oracle: MARKET_ORACLE,
            irm: MARKET_IRM,
            lltv: MARKET_LLTV
        });
    }
}
