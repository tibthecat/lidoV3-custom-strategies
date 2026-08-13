// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {AllowList} from "src/AllowList.sol";
import {StvStETHPool} from "src/StvStETHPool.sol";
import {WithdrawalQueue} from "src/WithdrawalQueue.sol";

import {ICompositeChild} from "src/interfaces/ICompositeChild.sol";
import {IStrategy} from "src/interfaces/IStrategy.sol";
import {IStrategyCallForwarder} from "src/interfaces/IStrategyCallForwarder.sol";
import {ISwapAdapter} from "src/interfaces/ISwapAdapter.sol";
import {IWETH} from "src/interfaces/IWETH.sol";
import {IWstETH} from "src/interfaces/core/IWstETH.sol";
import {IMorpho, Id, Market, MarketParams, Position} from "src/interfaces/morpho/IMorpho.sol";
import {IMorphoOracle} from "src/interfaces/morpho/IMorphoOracle.sol";
import {IMorphoRepayCallback} from "src/interfaces/morpho/IMorphoRepayCallback.sol";
import {IMorphoSupplyCollateralCallback} from "src/interfaces/morpho/IMorphoSupplyCollateralCallback.sol";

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
 *    call therefore asserts/sweeps so that NO wstETH or WETH is left on the strategy when it returns
 *    (_assertNoStrategyResidue). The plain supply() and synchronous requestExitByWsteth() paths keep
 *    custody in the forwarder entirely — the forwarder itself calls supplyCollateral /
 *    withdrawCollateral — so the caveat bites only on the leveraged build/unwind legs.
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
contract MorphoLeverageStrategy is
    IStrategy,
    ICompositeChild,
    IMorphoSupplyCollateralCallback,
    IMorphoRepayCallback,
    AllowList,
    FeaturePausable,
    StrategyCallForwarderRegistry
{
    using SafeERC20 for IERC20;

    // ================================================================================
    // CONSTANTS / ROLES
    // ================================================================================

    bytes32 public constant SUPPLY_FEATURE = keccak256("SUPPLY_FEATURE");
    bytes32 public constant SUPPLY_PAUSE_ROLE = keccak256("SUPPLY_PAUSE_ROLE");
    bytes32 public constant SUPPLY_RESUME_ROLE = keccak256("SUPPLY_RESUME_ROLE");

    /// @dev Leverage has its own pausable feature so building leverage can be killed in a crisis
    /// without freezing plain supply or exits. Unwinding is deliberately NOT gated by it — a user
    /// must always be able to deleverage/exit, even while new leverage is paused.
    bytes32 public constant LEVERAGE_FEATURE = keccak256("LEVERAGE_FEATURE");
    bytes32 public constant LEVERAGE_PAUSE_ROLE = keccak256("LEVERAGE_PAUSE_ROLE");
    bytes32 public constant LEVERAGE_RESUME_ROLE = keccak256("LEVERAGE_RESUME_ROLE");

    /// @dev Morpho's oracle price fixed-point scale.
    uint256 internal constant ORACLE_PRICE_SCALE = 1e36;
    uint256 internal constant WAD = 1e18;

    /// @dev In-flight operation discriminator, gating the Morpho callbacks. A callback that fires
    /// with OP_NONE set (no operation genuinely in flight) is rejected.
    uint8 internal constant OP_NONE = 0;
    uint8 internal constant OP_BUILD = 1;
    uint8 internal constant OP_UNWIND = 2;

    // ================================================================================
    // IMMUTABLES
    // ================================================================================

    address public immutable POOL;
    IWstETH public immutable WSTETH;

    IMorpho public immutable MORPHO;
    IERC20 public immutable WETH;
    ISwapAdapter public immutable SWAP_ADAPTER;

    /// @dev 1e18-scaled health-factor floor. ADVISORY ONLY — deliberately NOT enforced on-chain. The
    /// authoritative gate is the caller-supplied minCollateralAfter/maxDebtAfter post-conditions,
    /// which keep the correctness path oracle-free (see design note #1); enforcing a health floor here
    /// would require reading the market oracle on the authoritative path, which this design avoids.
    /// It is published so keepers/UIs can compare it against healthFactorOf() and so the intended
    /// safety margin is pinned at deploy time.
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
        /// @dev Set to OP_BUILD/OP_UNWIND for the duration of a leveraged operation; the Morpho
        /// callbacks read it to confirm an operation is genuinely in flight.
        uint8 currentOp;
        /// @dev Whether a forwarder has already granted this strategy Morpho authorization. Set once,
        /// lazily, on the forwarder's first leveraged supply.
        mapping(address forwarder => bool authorized) morphoAuthorized;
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
    error DeadlinePassed(uint256 deadline);
    error UnauthorizedCallback(address caller);
    error NoOperationInFlight(uint8 expected);
    error SwapExceedsWithdraw(uint256 wstethToSwap, uint256 collateralToWithdraw);
    error CollateralBelowMin(uint256 collateral, uint256 minCollateralAfter);
    error DebtAboveMax(uint256 debt, uint256 maxDebtAfter);
    error StrategyResidue(uint256 wsteth, uint256 weth);
    error UnexpectedETH(address sender);

    // ================================================================================
    // EVENTS
    // ================================================================================

    event LeverageBuilt(address indexed user, uint256 borrowWeth, uint256 wstethMinted);
    event LeverageUnwound(address indexed user, uint256 repaidWeth, uint256 collateralWithdrawn);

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
            _grantRole(LEVERAGE_PAUSE_ROLE, supplyPauser_);
        }

        _initializeAllowList(admin_);
        __AccessControlEnumerable_init();

        // Ship paused on the proxy (see @dev above). Both features start paused; nothing in src/
        // grants either resume role, so the timelock must grant them and resume to go live.
        _pauseFeature(SUPPLY_FEATURE);
        _pauseFeature(LEVERAGE_FEATURE);
    }

    /// @dev Only ever expected to receive ETH from IWETH.withdraw() while unwrapping the WETH borrowed
    /// inside onMorphoSupplyCollateral. Guarded so stray ETH sent directly here can't get stuck.
    receive() external payable {
        if (msg.sender != address(WETH)) revert UnexpectedETH(msg.sender);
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

    function pauseLeverage() external onlyRole(LEVERAGE_PAUSE_ROLE) {
        _pauseFeature(LEVERAGE_FEATURE);
    }

    function resumeLeverage() external onlyRole(LEVERAGE_RESUME_ROLE) {
        _resumeFeature(LEVERAGE_FEATURE);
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
            _mintAndSupplyBaseCollateral(fwd, address(fwd), wstethToMint);
        }

        emit StrategySupplied(user, referral, msg.value, stv, wstethToMint, params);
    }

    /// @dev Base (unlevered) collateral leg shared by supply() and supplyLeveraged(): the forwarder
    /// mints wstETH and supplies it as its own Morpho collateral with empty callback data, so Morpho
    /// pulls the wstETH straight from the forwarder and custody never leaves it.
    function _mintAndSupplyBaseCollateral(IStrategyCallForwarder fwd, address forwarder, uint256 wstethToMint) private {
        fwd.doCall(POOL, abi.encodeWithSelector(StvStETHPool.mintWsteth.selector, wstethToMint));
        fwd.doCall(address(WSTETH), abi.encodeWithSelector(WSTETH.approve.selector, address(MORPHO), wstethToMint));
        fwd.doCall(
            address(MORPHO),
            abi.encodeWithSelector(
                IMorpho.supplyCollateral.selector, _marketParams(), wstethToMint, forwarder, bytes("")
            )
        );
    }

    // =================================================================================
    // LEVERAGE — BUILD
    // =================================================================================

    /// @notice Caller-supplied sizing + post-conditions for a leveraged build/unwind. All amounts
    /// are supplied off-chain (no on-chain oracle in the authoritative path — see design note #1);
    /// the raw-amount post-conditions are the on-chain gate.
    struct LeverageParams {
        /// @dev Build: WETH to borrow against the enlarged position. Unwind: WETH debt to repay.
        uint256 borrowWeth;
        /// @dev Build only: wstETH to mint from the borrowed ETH and supply as extra collateral.
        uint256 wstethToMintFromBorrow;
        /// @dev Unwind only: collateral wstETH to swap back to WETH to fund the repay (<= the
        /// unwind's collateralToWithdraw). The un-swapped remainder is returned to the forwarder.
        uint256 wstethToSwap;
        /// @dev Unwind only: WETH slippage floor on the swap. Must cover borrowWeth to close the repay.
        uint256 minSwapOut;
        /// @dev Post-condition: forwarder collateral must be >= this after the operation.
        uint256 minCollateralAfter;
        /// @dev Post-condition: forwarder debt (in WETH assets) must be <= this after the operation.
        uint256 maxDebtAfter;
        /// @dev Latest block.timestamp the operation may execute at.
        uint256 deadline;
    }

    /**
     * @notice Opens or adds to a leveraged position in one transaction. First supplies `wstethToMint`
     * of base collateral exactly like supply(), then — if `p.borrowWeth != 0` — builds leverage:
     * calls Morpho supplyCollateral for `p.wstethToMintFromBorrow` with THIS strategy as caller so
     * the onMorphoSupplyCollateral callback fires, borrows `p.borrowWeth` WETH against the
     * just-credited position, unwraps it to ETH, stakes it through the pool and mints
     * `p.wstethToMintFromBorrow` of wstETH natively, and hands that wstETH to Morpho as the promised
     * collateral. The pool's own minting-capacity cap bounds `p.wstethToMintFromBorrow`; Morpho's own
     * health check bounds `p.borrowWeth`; and the caller-supplied `minCollateralAfter`/`maxDebtAfter`
     * are asserted afterwards.
     * @param referral Referral forwarded to the pool's ETH deposits.
     * @param wstethToMint Base wstETH to mint and supply (may be 0 to lever only fresh ETH).
     * @param p Leverage sizing + post-conditions (see LeverageParams).
     * @return stv stv minted for the ETH supplied via msg.value.
     */
    function supplyLeveraged(address referral, uint256 wstethToMint, LeverageParams calldata p)
        external
        payable
        nonReentrant
        returns (uint256 stv)
    {
        if (block.timestamp > p.deadline) revert DeadlinePassed(p.deadline);
        if (msg.value == 0 && wstethToMint == 0 && p.borrowWeth == 0) {
            revert ZeroArgument("msg.value, wstethToMint and borrowWeth");
        }
        _checkFeatureNotPaused(SUPPLY_FEATURE);
        _checkFeatureNotPaused(LEVERAGE_FEATURE);

        address user = _msgSender();
        if (ALLOW_LIST_ENABLED && !isAllowListed(user)) revert NotAllowListed(user);

        IStrategyCallForwarder fwd = _getOrCreateCallForwarder(user);
        address forwarder = address(fwd);

        if (msg.value > 0) {
            stv = StvStETHPool(payable(POOL)).depositETH{value: msg.value}(forwarder, referral);
        }
        if (wstethToMint > 0) {
            _mintAndSupplyBaseCollateral(fwd, forwarder, wstethToMint);
        }

        if (p.borrowWeth > 0) {
            _ensureAuthorized(fwd, forwarder);

            MorphoLeverageStrategyStorage storage $ = _getStorage();
            $.currentOp = OP_BUILD;
            // Morpho pulls the promised collateral from THIS strategy after the callback returns.
            WSTETH.approve(address(MORPHO), p.wstethToMintFromBorrow);
            MORPHO.supplyCollateral(
                _marketParams(), p.wstethToMintFromBorrow, forwarder, abi.encode(forwarder, referral, p.borrowWeth)
            );
            $.currentOp = OP_NONE;

            _assertNoStrategyResidue();
            _checkPostConditions(forwarder, p.minCollateralAfter, p.maxDebtAfter);
            emit LeverageBuilt(user, p.borrowWeth, p.wstethToMintFromBorrow);
        }

        emit StrategySupplied(user, referral, msg.value, stv, wstethToMint, abi.encode(p.borrowWeth));
    }

    /// @inheritdoc IMorphoSupplyCollateralCallback
    /// @dev Build leg. Fired by Morpho on this strategy after the position is credited with the
    /// promised collateral but before Morpho pulls it. Borrows WETH on the forwarder's behalf,
    /// unwraps to ETH, stakes it through the pool and mints the promised wstETH natively (design note
    /// #0 — never a DEX buy), then routes that wstETH here so Morpho can pull it.
    function onMorphoSupplyCollateral(uint256 assets, bytes calldata data) external {
        if (msg.sender != address(MORPHO)) revert UnauthorizedCallback(msg.sender);
        MorphoLeverageStrategyStorage storage $ = _getStorage();
        if ($.currentOp != OP_BUILD) revert NoOperationInFlight(OP_BUILD);

        (address forwarder, address referral, uint256 borrowWeth) = abi.decode(data, (address, address, uint256));

        // Debt is opened in the forwarder's name; the WETH lands here (the caller of borrow).
        MORPHO.borrow(_marketParams(), borrowWeth, 0, forwarder, address(this));
        IWETH(address(WETH)).withdraw(borrowWeth);

        StvStETHPool(payable(POOL)).depositETH{value: borrowWeth}(forwarder, referral);
        IStrategyCallForwarder fwd = IStrategyCallForwarder(forwarder);
        fwd.doCall(POOL, abi.encodeWithSelector(StvStETHPool.mintWsteth.selector, assets));
        // Route the freshly-minted wstETH to this strategy so Morpho can pull it as the collateral.
        fwd.safeTransferERC20(address(WSTETH), address(this), assets);
    }

    // =================================================================================
    // LEVERAGE — UNWIND
    // =================================================================================

    /**
     * @notice Unwinds (fully or partially) a leveraged position. Repays `p.borrowWeth` of the
     * forwarder's WETH debt through Morpho's repay callback: Morpho reduces the debt first, then
     * fires onMorphoRepay, inside which this strategy withdraws `collateralToWithdraw` of collateral,
     * swaps `p.wstethToSwap` of it back to WETH via the swap adapter (floor `p.minSwapOut`, which must
     * cover the repay), and leaves that WETH for Morpho to pull. Any WETH the swap over-recovered and
     * the un-swapped wstETH are swept back to the forwarder. NOT gated by LEVERAGE_FEATURE — a user
     * can always deleverage.
     *
     * CLOSE-ALL: set `p.borrowWeth == type(uint256).max` to fully close the position. Repaying by
     * assets cannot clear a Morpho debt to zero — the ceil-rounded full debt maps to more shares than
     * the position holds and underflows — so a full close repays the forwarder's entire `borrowShares`
     * directly. Size `p.wstethToSwap` / `p.minSwapOut` against the current debt (see debtWethOf), which
     * is the amount Morpho will actually pull.
     * @param collateralToWithdraw wstETH collateral to withdraw from Morpho (>= p.wstethToSwap).
     * @param p Unwind sizing + post-conditions (see LeverageParams).
     */
    function unwind(uint256 collateralToWithdraw, LeverageParams calldata p) external nonReentrant {
        if (block.timestamp > p.deadline) revert DeadlinePassed(p.deadline);
        if (collateralToWithdraw == 0) revert ZeroArgument("collateralToWithdraw");
        if (p.borrowWeth == 0) revert ZeroArgument("borrowWeth");
        if (p.wstethToSwap > collateralToWithdraw) revert SwapExceedsWithdraw(p.wstethToSwap, collateralToWithdraw);

        address user = _msgSender();
        IStrategyCallForwarder fwd = _getOrCreateCallForwarder(user);
        address forwarder = address(fwd);

        // Close-all repays by shares (see NatSpec); a partial unwind repays by assets.
        uint256 repayAssets = p.borrowWeth;
        uint256 repayShares = 0;
        if (p.borrowWeth == type(uint256).max) {
            repayShares = uint256(MORPHO.position(MARKET_ID, forwarder).borrowShares);
            if (repayShares == 0) revert ZeroArgument("borrowShares");
            repayAssets = 0;
        }

        MorphoLeverageStrategyStorage storage $ = _getStorage();
        $.currentOp = OP_UNWIND;
        (uint256 repaidAssets,) = MORPHO.repay(
            _marketParams(),
            repayAssets,
            repayShares,
            forwarder,
            abi.encode(forwarder, collateralToWithdraw, p.wstethToSwap, p.minSwapOut)
        );
        $.currentOp = OP_NONE;

        // Sweep everything the unwind left here back to the forwarder: the un-swapped wstETH, and any
        // WETH the swap over-recovered beyond the repay (the swap is sized against worst-case
        // slippage). Between transactions this strategy holds nothing, so the whole balance is this
        // unwind's — sweeping makes "the strategy retains nothing" an unconditional post-condition.
        uint256 leftoverWsteth = IERC20(address(WSTETH)).balanceOf(address(this));
        if (leftoverWsteth != 0) IERC20(address(WSTETH)).safeTransfer(forwarder, leftoverWsteth);
        uint256 leftoverWeth = WETH.balanceOf(address(this));
        if (leftoverWeth != 0) WETH.safeTransfer(forwarder, leftoverWeth);

        _assertNoStrategyResidue();
        _checkPostConditions(forwarder, p.minCollateralAfter, p.maxDebtAfter);
        emit LeverageUnwound(user, repaidAssets, collateralToWithdraw);
    }

    /// @inheritdoc IMorphoRepayCallback
    /// @dev Unwind leg. Fired by Morpho on this strategy after the forwarder's debt is reduced but
    /// before Morpho pulls the repay WETH. The reduced debt is what makes the collateral movable:
    /// this withdraws it (the forwarder authorized this strategy at build time), swaps part back to
    /// WETH, and approves Morpho to pull `assets` of it. Leftovers are swept in unwind().
    function onMorphoRepay(uint256 assets, bytes calldata data) external {
        if (msg.sender != address(MORPHO)) revert UnauthorizedCallback(msg.sender);
        MorphoLeverageStrategyStorage storage $ = _getStorage();
        if ($.currentOp != OP_UNWIND) revert NoOperationInFlight(OP_UNWIND);

        (address forwarder, uint256 collateralToWithdraw, uint256 wstethToSwap, uint256 minSwapOut) =
            abi.decode(data, (address, uint256, uint256, uint256));

        MORPHO.withdrawCollateral(_marketParams(), collateralToWithdraw, forwarder, address(this));

        if (wstethToSwap > 0) {
            WSTETH.approve(address(SWAP_ADAPTER), wstethToSwap);
            SWAP_ADAPTER.swapExactInput(address(WSTETH), address(WETH), wstethToSwap, minSwapOut, address(this));
        }

        // Morpho pulls `assets` WETH from this strategy after the callback returns.
        WETH.approve(address(MORPHO), assets);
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

    // ================================================================================
    // ICompositeChild
    // ================================================================================

    /// @inheritdoc ICompositeChild
    /// @dev Sync ONLY covers the unleveraged supply()/requestExitByWsteth() paths — both settle
    ///      synchronously (see their NatSpec). A composite must never route supplyLeveraged()/unwind()
    ///      through this strategy: those are multi-step, caller-sized operations that don't fit
    ///      IStrategy's supply/exit shape at all, leveraged or not.
    function exitModel() external pure returns (ExitModel) {
        return ExitModel.Sync;
    }

    /// @inheritdoc ICompositeChild
    /// @dev Same live collateral balance as {wstethOf} — Morpho collateral does not rebase, so this is
    ///      exactly what an unleveraged position redeems for.
    function previewRedeemWsteth(address user) external view returns (uint256) {
        Position memory p = MORPHO.position(MARKET_ID, address(getStrategyCallForwarderAddress(user)));
        return uint256(p.collateral);
    }

    /// @inheritdoc ICompositeChild
    /// @dev The Morpho withdrawal already settled in requestExitByWsteth, so any live (non-finalized)
    ///      request is claimable immediately.
    function isClaimable(bytes32 requestId) external view returns (bool) {
        ExitRequest storage request = _getStorage().exitRequests[requestId];
        return request.user != address(0) && !request.finalized;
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

    /// @notice Live outstanding WETH debt (in assets) of the user's forwarder.
    function debtWethOf(address _user) external view returns (uint256) {
        Position memory p = MORPHO.position(MARKET_ID, address(getStrategyCallForwarderAddress(_user)));
        return _debtAssets(p.borrowShares);
    }

    /**
     * @notice UI-ONLY, NON-AUTHORITATIVE health factor (1e18-scaled) of the user's forwarder,
     * type(uint256).max if it has no debt. Unlike everything on the state-changing path, this DOES
     * read the market oracle (see design note #1) — it exists for front-ends, and nothing in this
     * contract's correctness depends on it. The authoritative gates are the caller-supplied
     * minCollateralAfter/maxDebtAfter post-conditions.
     */
    function healthFactorOf(address _user) external view returns (uint256 healthFactor) {
        Position memory p = MORPHO.position(MARKET_ID, address(getStrategyCallForwarderAddress(_user)));
        uint256 debt = _debtAssets(p.borrowShares);
        if (debt == 0) return type(uint256).max;

        uint256 price = IMorphoOracle(MARKET_ORACLE).price();
        uint256 collateralValue = Math.mulDiv(uint256(p.collateral), price, ORACLE_PRICE_SCALE);
        uint256 maxBorrow = Math.mulDiv(collateralValue, MARKET_LLTV, WAD);
        healthFactor = Math.mulDiv(maxBorrow, WAD, debt);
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

    /// @dev Grants this strategy Morpho authorization over the forwarder's position, once, lazily.
    /// One authorization covers borrow + withdraw uniformly (design note #3); repay needs none.
    function _ensureAuthorized(IStrategyCallForwarder fwd, address forwarder) private {
        MorphoLeverageStrategyStorage storage $ = _getStorage();
        if ($.morphoAuthorized[forwarder]) return;

        fwd.doCall(address(MORPHO), abi.encodeWithSelector(IMorpho.setAuthorization.selector, address(this), true));
        $.morphoAuthorized[forwarder] = true;
    }

    /// @dev Converts borrow shares to WETH assets, rounding up (never understates what is owed).
    function _debtAssets(uint256 borrowShares) internal view returns (uint256) {
        if (borrowShares == 0) return 0;
        Market memory m = MORPHO.market(MARKET_ID);
        if (m.totalBorrowShares == 0) return 0;
        return Math.mulDiv(borrowShares, m.totalBorrowAssets, m.totalBorrowShares, Math.Rounding.Ceil);
    }

    /// @dev Authoritative, oracle-free leverage gate: the forwarder's raw collateral and WETH debt
    /// must land within the caller-supplied bounds after the operation.
    function _checkPostConditions(address forwarder, uint256 minCollateralAfter, uint256 maxDebtAfter) internal view {
        Position memory p = MORPHO.position(MARKET_ID, forwarder);
        uint256 collateral = uint256(p.collateral);
        uint256 debt = _debtAssets(p.borrowShares);
        if (collateral < minCollateralAfter) revert CollateralBelowMin(collateral, minCollateralAfter);
        if (debt > maxDebtAfter) revert DebtAboveMax(debt, maxDebtAfter);
    }

    /// @dev Enforces the custody caveat: no wstETH or WETH may be left on the strategy at the end of a
    /// state-changing leveraged call (see contract-level note #3).
    function _assertNoStrategyResidue() internal view {
        uint256 wstethBal = IERC20(address(WSTETH)).balanceOf(address(this));
        uint256 wethBal = WETH.balanceOf(address(this));
        if (wstethBal != 0 || wethBal != 0) revert StrategyResidue(wstethBal, wethBal);
    }
}
