// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {AllowList} from "src/AllowList.sol";
import {StvStETHPool} from "src/StvStETHPool.sol";
import {WithdrawalQueue} from "src/WithdrawalQueue.sol";

import {IStrategy} from "src/interfaces/IStrategy.sol";
import {IStrategyCallForwarder} from "src/interfaces/IStrategyCallForwarder.sol";
import {ISwapAdapter} from "src/interfaces/ISwapAdapter.sol";
import {IWETH} from "src/interfaces/IWETH.sol";
import {IAaveFlashLoanSimpleReceiver} from "src/interfaces/aave/IAaveFlashLoanSimpleReceiver.sol";
import {IAavePool} from "src/interfaces/aave/IAavePool.sol";
import {IAaveVariableDebtToken} from "src/interfaces/aave/IAaveVariableDebtToken.sol";
import {IWstETH} from "src/interfaces/core/IWstETH.sol";

import {StrategyCallForwarderRegistry} from "src/strategy/StrategyCallForwarderRegistry.sol";
import {FeaturePausable} from "src/utils/FeaturePausable.sol";

/**
 * @title AaveLeverageStrategy
 * @notice Phase 3 of the Aave integration: builds on AaveStrategy's supply-only mechanics
 * (Phase 2) by optionally opening a leveraged loop on top of the user's base wstETH collateral.
 * Building leverage flash-borrows WETH, unwraps it to native ETH, stakes it via the pool's own
 * depositETH()/mintWsteth() (the same native issuance path the base position already uses), and
 * supplies the newly minted wstETH as additional Aave collateral before borrowing WETH against
 * the enlarged position to repay the flash loan. Unwinding runs the reverse: flash-borrow WETH to
 * repay debt, withdraw collateral, and — because there is no synchronous "unstake" primitive —
 * swap part of that collateral back to WETH via a pluggable ISwapAdapter to close the flash loan.
 *
 * @dev Deliberate design choices worth flagging for reviewers:
 *
 * 0. BUILD MINTS NATIVELY; ONLY UNWIND SWAPS. An earlier draft of this strategy swapped
 *    flash-borrowed WETH for wstETH on the open market on both legs. That was wrong for the build
 *    leg: buying wstETH on a DEX sources it from whatever's for sale, contributing nothing to the
 *    node operator's actual stake — defeating the point of routing TVL through this vault — while
 *    also paying an avoidable DEX fee/slippage and depending on external liquidity depth that has
 *    nothing to do with Aave or Lido. Minting via depositETH()/mintWsteth() is free of both
 *    problems and reuses exactly the primitives AaveStrategy's plain supply() already relies on.
 *    The unwind leg cannot use the same trick: converting wstETH back to spendable ETH requires
 *    Lido's real (asynchronous, unbonding-delayed) withdrawal queue, which cannot complete inside
 *    a single flash-loan transaction. A market swap is therefore the only way to obtain WETH
 *    atomically when unwinding — this is inherent to leveraged liquid-staking positions in
 *    general, not a shortcut specific to this contract.
 *
 * 1. NO ON-CHAIN PRICE ORACLE. The exact flash-borrow amount and how much wstETH to mint against
 *    the new stake (build), or how much collateral to swap back to WETH (unwind), are supplied by
 *    the caller (typically a keeper or front-end with a live view of price and the pool's minting
 *    capacity), not derived on-chain from any price feed this contract trusts. This mirrors the
 *    Phase 2 decision to pass the aToken address in explicitly rather than decode it from Aave's
 *    ReserveData on-chain: avoiding an on-chain price dependency avoids coupling correctness to a
 *    specific oracle's availability/manipulability. The contract's on-chain safety nets are the
 *    pool's own minting-capacity check (build), the swap adapter's slippage floor (unwind), and a
 *    post-condition health-factor check after every state-changing leverage operation. Callers
 *    that get their off-chain numbers wrong will see the transaction revert, not a silently bad
 *    position.
 *
 * 2. SINGLE-TRANSACTION FLASHLOAN LEVERAGE, NOT ITERATIVE LOOPING. "Leveraged loop" describes the
 *    strategy category; the mechanism here reaches a target exposure in one flash-loan round
 *    trip rather than repeated supply/borrow/swap/supply transactions. This is both cheaper and
 *    avoids leaving the position in a series of intermediate, individually-suboptimal states if a
 *    later loop iteration were to fail or be front-run.
 *
 * 3. A SHARED FLASH-LOAN RECEIVER, NOT A PER-USER ONE. Aave calls back into whichever address
 *    initiated flashLoanSimple, and StrategyCallForwarder (the per-user proxy used everywhere
 *    else in this codebase for custody) has no executeOperation implementation and is not
 *    upgraded to have one — it stays a generic, minimal forwarder. This strategy contract itself
 *    is therefore the flash-loan receiver, and it borrows WETH `onBehalfOf` the user's forwarder
 *    via Aave's credit-delegation mechanism: the forwarder calls
 *    `DEBT_WETH.approveDelegation(strategy, amount)` before the strategy can open debt in its
 *    name. That grant is made *per transaction, for exactly the amount owed*, inside the
 *    flash-loan callback, and the borrow consumes it — so between transactions a forwarder has
 *    zero outstanding borrow authority. The alternative (grant once, unlimited, lazily on first
 *    use) is cheaper but leaves every user permanently exposed to whatever this proxy is upgraded
 *    to; opening debt in someone's name is the one power here that creates an obligation rather
 *    than moving an asset, so it is scoped as tightly as the mechanism allows. Repaying debt and
 *    supplying collateral on someone else's behalf needs no delegation in Aave v3 — only
 *    borrowing does — so the unwind path does not need it.
 *
 * 4. HEALTH FACTOR IS THE ONLY RISK GATE IN THIS PHASE. There is no separate leverage-multiple
 *    cap, no automated deleveraging/liquidation-protection bot, and no interest-rate-mode
 *    handling beyond variable-rate borrowing. Liquidation risk from wstETH/ETH depeg or an Aave
 *    liquidity crunch on the WETH side is real and is *not* mitigated beyond the
 *    `MIN_HEALTH_FACTOR_WAD` constructor parameter; whoever operates this in production is
 *    expected to run their own health-factor monitoring and proactive-deleverage keeper.
 */
contract AaveLeverageStrategy is
    IStrategy,
    IAaveFlashLoanSimpleReceiver,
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

    uint16 internal constant AAVE_REFERRAL_CODE = 0;
    uint256 internal constant VARIABLE_RATE_MODE = 2;
    uint256 internal constant BPS_DENOMINATOR = 10_000;

    /// @dev Flash-loan operation discriminators, packed as the first word of `executeOperation`'s params.
    uint8 internal constant OP_BUILD = 1;
    uint8 internal constant OP_UNWIND = 2;

    // ================================================================================
    // IMMUTABLES
    // ================================================================================

    address public immutable POOL;
    IWstETH public immutable WSTETH;

    IAavePool public immutable AAVE_POOL;
    IERC20 public immutable A_WSTETH;
    IERC20 public immutable WETH;
    IAaveVariableDebtToken public immutable DEBT_WETH;
    ISwapAdapter public immutable SWAP_ADAPTER;

    /// @dev 1e18-scaled floor. Every leverage-changing call reverts if it would leave the
    /// forwarder's Aave health factor below this after the fact. Must be set with real margin
    /// above Aave's own liquidation threshold (1e18) to absorb price movement between the
    /// off-chain quote a caller used and this transaction's execution.
    uint256 public immutable MIN_HEALTH_FACTOR_WAD;

    /// @dev Aave efficiency-mode category the per-user forwarders opt into, or 0 to stay out of
    /// E-Mode entirely. wstETH-collateral/WETH-debt looping is only economically viable inside the
    /// ETH-correlated category: outside it the liquidation threshold is far lower, so the same
    /// health-factor floor permits dramatically less leverage. The id is a property of the target
    /// Aave market (Core and Prime number their categories independently), which is why it is
    /// supplied at deploy time rather than discovered on-chain.
    uint8 public immutable E_MODE_CATEGORY_ID;

    // ================================================================================
    // STORAGE
    // ================================================================================

    struct ExitRequest {
        address user;
        uint256 wsteth;
        bool finalized;
    }

    /// @custom:storage-location erc7201:pool.storage.AaveLeverageStrategy
    struct AaveLeverageStrategyStorage {
        mapping(bytes32 requestId => ExitRequest request) exitRequests;
        mapping(address user => uint256 nonce) exitNonce;
        bool reentrancyLocked;
    }

    // keccak256(abi.encode(uint256(keccak256("pool.storage.AaveLeverageStrategy")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant AAVE_LEVERAGE_STRATEGY_STORAGE_LOCATION =
        0x8f6fdaed64fb2211c993128b56c2907d045a969979eb8b7a00ae2863ec742000;

    function _getStorage() internal pure returns (AaveLeverageStrategyStorage storage $) {
        assembly {
            $.slot := AAVE_LEVERAGE_STRATEGY_STORAGE_LOCATION
        }
    }

    // ================================================================================
    // ERRORS
    // ================================================================================

    error ZeroArgument(string name);
    error ExitRequestNotFound(bytes32 requestId);
    error NotExitRequestOwner(bytes32 requestId, address caller);
    error ExitRequestAlreadyFinalized(bytes32 requestId);
    error UnsafeHealthFactor(uint256 healthFactor, uint256 minHealthFactor);
    error UnauthorizedFlashLoanCallback(address caller, address initiator);
    error UnknownFlashLoanOperation(uint8 op);
    error CollateralExceedsWithdrawAmount(uint256 wstethToSwapForRepay, uint256 collateralToWithdraw);
    error Reentrant();
    error UnexpectedETH(address sender);
    error SlippageTooHigh(uint256 maxSlippageBps);

    // ================================================================================
    // EVENTS
    // ================================================================================

    event LeverageBuilt(address indexed user, uint256 flashBorrowWeth, uint256 wstethMinted);
    event LeverageUnwound(address indexed user, uint256 flashBorrowWeth, uint256 collateralWithdrawn);

    // ================================================================================
    // MODIFIERS
    // ================================================================================

    modifier nonReentrant() {
        AaveLeverageStrategyStorage storage $ = _getStorage();
        if ($.reentrancyLocked) revert Reentrant();
        $.reentrancyLocked = true;
        _;
        $.reentrancyLocked = false;
    }

    // ================================================================================
    // CONSTRUCTOR / INITIALIZER
    // ================================================================================

    struct AaveLeverageConfig {
        bytes32 strategyId;
        address strategyCallForwarderImpl;
        address pool;
        IAavePool aavePool;
        address aToken;
        address weth;
        address debtWeth;
        ISwapAdapter swapAdapter;
        bool allowListEnabled;
        uint256 minHealthFactorWad;
        uint8 eModeCategoryId;
    }

    constructor(AaveLeverageConfig memory cfg)
        StrategyCallForwarderRegistry(cfg.strategyId, cfg.strategyCallForwarderImpl)
        AllowList(cfg.allowListEnabled)
    {
        if (address(cfg.aavePool) == address(0)) revert ZeroArgument("aavePool");
        if (cfg.aToken == address(0)) revert ZeroArgument("aToken");
        if (cfg.weth == address(0)) revert ZeroArgument("weth");
        if (cfg.debtWeth == address(0)) revert ZeroArgument("debtWeth");
        if (address(cfg.swapAdapter) == address(0)) revert ZeroArgument("swapAdapter");
        if (cfg.minHealthFactorWad <= 1e18) revert ZeroArgument("minHealthFactorWad");

        POOL = cfg.pool;
        WSTETH = IWstETH(address(StvStETHPool(payable(cfg.pool)).WSTETH()));

        AAVE_POOL = cfg.aavePool;
        A_WSTETH = IERC20(cfg.aToken);
        WETH = IERC20(cfg.weth);
        DEBT_WETH = IAaveVariableDebtToken(cfg.debtWeth);
        SWAP_ADAPTER = cfg.swapAdapter;
        MIN_HEALTH_FACTOR_WAD = cfg.minHealthFactorWad;
        E_MODE_CATEGORY_ID = cfg.eModeCategoryId;

        _pauseFeature(SUPPLY_FEATURE);

        _disableInitializers();
    }

    function initialize(address admin_, address supplyPauser_) external initializer {
        if (admin_ == address(0)) revert ZeroArgument("_admin");

        _grantRole(DEFAULT_ADMIN_ROLE, admin_);
        if (address(0) != supplyPauser_) {
            _grantRole(SUPPLY_PAUSE_ROLE, supplyPauser_);
        }

        _initializeAllowList(admin_);
        __AccessControlEnumerable_init();
    }

    /// @dev Only ever expected to receive ETH from IWETH.withdraw() while unwrapping the
    /// flash-borrowed WETH inside _executeBuild. Guarded so stray ETH sent directly to this
    /// contract doesn't get stuck with no recovery path.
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

    // =================================================================================
    // SUPPLY (build base collateral, optionally loop into extra leverage)
    // =================================================================================

    /**
     * @notice Mints `assets` of wstETH and supplies it into Aave as base collateral, exactly like
     * AaveStrategy. If `params` is non-empty, additionally builds a leveraged loop on top: decode
     * as (uint256 flashBorrowWeth, uint256 wstethToMint) and flash-borrow `flashBorrowWeth` WETH,
     * unwrap it to native ETH, stake it via the Pool's depositETH(), mint `wstethToMint` of wstETH
     * against that new stake via mintWsteth() (reverts if it exceeds the Pool's minting-capacity
     * cap for the forwarder), supply the minted wstETH as extra Aave collateral, then borrow
     * enough WETH on the forwarder's behalf to repay the flash loan plus its premium.
     * @param referral Referral address forwarded to the Pool's ETH deposit.
     * @param assets Amount of wstETH to mint via the Pool and supply into Aave as base collateral.
     * @param params Empty for supply-only (Phase 2 behavior); otherwise
     * abi.encode(uint256 flashBorrowWeth, uint256 wstethToMint) to also build leverage.
     * @return stv Amount of stv minted if ETH was supplied (0 if msg.value == 0).
     */
    function supply(address referral, uint256 assets, bytes calldata params)
        external
        payable
        nonReentrant
        returns (uint256 stv)
    {
        if (msg.value == 0 && assets == 0 && params.length == 0) {
            revert ZeroArgument("msg.value, assets and params");
        }
        _checkFeatureNotPaused(SUPPLY_FEATURE);
        address msgSender = _msgSender();
        if (ALLOW_LIST_ENABLED && !isAllowListed(msgSender)) {
            revert NotAllowListed(msgSender);
        }

        IStrategyCallForwarder callForwarder = _getOrCreateCallForwarder(msgSender);
        _ensureEMode(callForwarder);

        if (msg.value > 0) {
            stv = StvStETHPool(payable(POOL)).depositETH{value: msg.value}(address(callForwarder), referral);
        }

        if (assets != 0) {
            callForwarder.doCall(POOL, abi.encodeWithSelector(StvStETHPool.mintWsteth.selector, assets));
            callForwarder.doCall(
                address(WSTETH), abi.encodeWithSelector(WSTETH.approve.selector, address(AAVE_POOL), assets)
            );
            callForwarder.doCall(
                address(AAVE_POOL),
                abi.encodeWithSelector(
                    IAavePool.supply.selector, address(WSTETH), assets, address(callForwarder), AAVE_REFERRAL_CODE
                )
            );
        }

        if (params.length != 0) {
            (uint256 flashBorrowWeth, uint256 wstethToMint) = abi.decode(params, (uint256, uint256));
            if (flashBorrowWeth != 0) {
                // Borrow delegation is granted inside the callback, for exactly the amount owed,
                // and consumed by the borrow itself — see _executeBuild.
                AAVE_POOL.flashLoanSimple(
                    address(this),
                    address(WETH),
                    flashBorrowWeth,
                    abi.encode(OP_BUILD, address(callForwarder), referral, wstethToMint),
                    AAVE_REFERRAL_CODE
                );

                _checkHealthFactor(address(callForwarder));
                emit LeverageBuilt(msgSender, flashBorrowWeth, wstethToMint);
            }
        }

        emit StrategySupplied(msgSender, referral, msg.value, stv, assets, params);
    }

    /**
     * @dev Opts the forwarder into E-Mode if it is not already, before any collateral is supplied
     * or debt opened. Unlike borrow delegation this is not an authority grant — it is a setting on
     * the forwarder's own Aave account that only widens its own borrowing envelope, so it is set
     * once and left in place rather than scoped per transaction.
     *
     * Ordering matters: Aave rejects an E-Mode change that would leave the position unhealthy or
     * that strands debt outside the category, so it is applied at the top of supply(), before the
     * first collateral or borrow exists. Idempotent, and a no-op entirely when the strategy was
     * deployed with category 0 (E-Mode disabled).
     */
    function _ensureEMode(IStrategyCallForwarder callForwarder) internal {
        if (E_MODE_CATEGORY_ID == 0) return;
        if (AAVE_POOL.getUserEMode(address(callForwarder)) == E_MODE_CATEGORY_ID) return;

        callForwarder.doCall(
            address(AAVE_POOL), abi.encodeWithSelector(IAavePool.setUserEMode.selector, E_MODE_CATEGORY_ID)
        );
    }

    // =================================================================================
    // FLASH LOAN CALLBACK
    // =================================================================================

    /// @inheritdoc IAaveFlashLoanSimpleReceiver
    function executeOperation(address asset, uint256 amount, uint256 premium, address initiator, bytes calldata params)
        external
        returns (bool)
    {
        if (msg.sender != address(AAVE_POOL) || initiator != address(this)) {
            revert UnauthorizedFlashLoanCallback(msg.sender, initiator);
        }

        uint8 op = abi.decode(params[:32], (uint8));
        uint256 owed = amount + premium;

        if (op == OP_BUILD) {
            (, address forwarder, address referral, uint256 wstethToMint) =
                abi.decode(params, (uint8, address, address, uint256));
            _executeBuild(asset, amount, owed, forwarder, referral, wstethToMint);
        } else if (op == OP_UNWIND) {
            (, address forwarder, uint256 wstethToWithdraw, uint256 wstethToSwapForRepay, uint256 minWethOutFromSwap) =
                abi.decode(params, (uint8, address, uint256, uint256, uint256));
            _executeUnwind(amount, forwarder, wstethToWithdraw, wstethToSwapForRepay, minWethOutFromSwap);
        } else {
            revert UnknownFlashLoanOperation(op);
        }

        WETH.approve(address(AAVE_POOL), owed);
        return true;
    }

    /**
     * @dev Native staking path — no swap. Unwraps the flash-borrowed WETH to ETH, stakes it via
     * the Pool's own depositETH() (crediting stv to the forwarder, same as a plain supply() ETH
     * deposit), mints `wstethToMint` of wstETH against that new stake via mintWsteth() — which the
     * Pool itself reverts if it exceeds the forwarder's remaining minting capacity, so an
     * over-ambitious `wstethToMint` fails safely rather than under-collateralizing the vault —
     * then supplies the minted wstETH into Aave and borrows WETH on the forwarder's behalf to
     * repay the flash loan.
     */
    function _executeBuild(
        address asset,
        uint256 amount,
        uint256 owed,
        address forwarder,
        address referral,
        uint256 wstethToMint
    ) internal {
        IWETH(asset).withdraw(amount);
        StvStETHPool(payable(POOL)).depositETH{value: amount}(forwarder, referral);

        IStrategyCallForwarder callForwarder = IStrategyCallForwarder(forwarder);
        callForwarder.doCall(POOL, abi.encodeWithSelector(StvStETHPool.mintWsteth.selector, wstethToMint));
        callForwarder.doCall(
            address(WSTETH), abi.encodeWithSelector(WSTETH.approve.selector, address(AAVE_POOL), wstethToMint)
        );
        callForwarder.doCall(
            address(AAVE_POOL),
            abi.encodeWithSelector(
                IAavePool.supply.selector, address(WSTETH), wstethToMint, forwarder, AAVE_REFERRAL_CODE
            )
        );

        // Credit delegation is granted here, for exactly this borrow, and consumed by it — rather
        // than granted once and left standing. A forwarder therefore carries no borrow authority
        // between transactions, which matters because this strategy sits behind an upgradeable
        // proxy: a standing unlimited delegation would let any future implementation open debt in
        // a user's name without their involvement.
        callForwarder.doCall(
            address(DEBT_WETH), abi.encodeWithSelector(DEBT_WETH.approveDelegation.selector, address(this), owed)
        );

        // Debt is opened in the forwarder's name; the borrowed WETH lands here (the caller of
        // borrow()) so it can be used to repay the flash loan below.
        AAVE_POOL.borrow(asset, owed, VARIABLE_RATE_MODE, AAVE_REFERRAL_CODE, forwarder);

        // Aave decrements the allowance by the amount borrowed, so the grant above should already
        // be spent to exactly zero. Clearing any residual makes "no standing delegation" an
        // unconditional post-condition rather than a bet on Aave's internal accounting staying as
        // it is; in the expected case the branch is not taken and this costs one storage read.
        if (DEBT_WETH.borrowAllowance(forwarder, address(this)) != 0) {
            callForwarder.doCall(
                address(DEBT_WETH),
                abi.encodeWithSelector(DEBT_WETH.approveDelegation.selector, address(this), uint256(0))
            );
        }
    }

    /**
     * @dev Order matters here, and it is the reason no aToken ever changes hands. Aave gates both
     * aToken transfers (via Pool.finalizeTransfer) and withdrawals on the holder's health factor
     * *after* the operation, so a leveraged forwarder cannot part with its collateral while its
     * debt is still outstanding — any attempt to move the aWSTETH out ahead of the flash loan
     * reverts on the real protocol. Repaying first inside this callback clears (or shrinks) that
     * debt, which is what makes the collateral movable at all.
     *
     * Once the debt is repaid, the forwarder withdraws its *own* collateral: Aave's
     * withdraw(asset, amount, to) burns aTokens from msg.sender — the forwarder, acting through
     * doCall — and sends the underlying wstETH to `to`, this contract, which then has raw wstETH
     * to swap. If the flash loan only covers part of the debt, Aave's own post-withdrawal health
     * check bounds how much collateral can leave, so an over-ambitious `wstethToWithdraw` fails
     * safely rather than leaving the position undercollateralized.
     */
    function _executeUnwind(
        uint256 amount,
        address forwarder,
        uint256 wstethToWithdraw,
        uint256 wstethToSwapForRepay,
        uint256 minWethOutFromSwap
    ) internal {
        WETH.approve(address(AAVE_POOL), amount);
        AAVE_POOL.repay(address(WETH), amount, VARIABLE_RATE_MODE, forwarder);

        IStrategyCallForwarder callForwarder = IStrategyCallForwarder(forwarder);
        callForwarder.doCall(
            address(AAVE_POOL),
            abi.encodeWithSelector(IAavePool.withdraw.selector, address(WSTETH), wstethToWithdraw, address(this))
        );

        WSTETH.approve(address(SWAP_ADAPTER), wstethToSwapForRepay);
        SWAP_ADAPTER.swapExactInput(
            address(WSTETH), address(WETH), wstethToSwapForRepay, minWethOutFromSwap, address(this)
        );
    }

    // =================================================================================
    // EXIT
    // =================================================================================

    /**
     * @notice Withdraws collateral from Aave back to the user's forwarder. If the forwarder has
     * no outstanding debt, or `params` is empty, this behaves exactly like AaveStrategy's plain
     * synchronous withdraw. Otherwise `params` must decode as
     * (uint256 flashBorrowWethForRepay, uint256 wstethToSwapForRepay, uint256 minWethOutFromSwap):
     * flash-borrows `flashBorrowWethForRepay` WETH, repays that much of the forwarder's debt,
     * withdraws `_wsteth` of collateral, swaps `wstethToSwapForRepay` of it back to WETH to close
     * the flash loan, and sends the remainder to the forwarder. The caller (a keeper/front-end
     * with a live price) is responsible for choosing amounts that leave the position healthy —
     * see the contract-level NatSpec on why there is no on-chain price oracle backing this.
     * @param _wsteth Amount of wstETH collateral to withdraw from Aave.
     * @param _params Empty for a plain withdraw; otherwise the deleverage parameters above.
     * @return requestId Locally-generated request id.
     */
    function requestExitByWsteth(uint256 _wsteth, bytes calldata _params)
        external
        nonReentrant
        returns (bytes32 requestId)
    {
        if (_wsteth == 0) revert ZeroArgument("_wsteth");

        address msgSender = _msgSender();
        IStrategyCallForwarder callForwarder = _getOrCreateCallForwarder(msgSender);
        address forwarder = address(callForwarder);

        uint256 flashBorrowWethForRepay;
        if (_params.length != 0) {
            uint256 wstethToSwapForRepay;
            uint256 minWethOutFromSwap;
            (flashBorrowWethForRepay, wstethToSwapForRepay, minWethOutFromSwap) =
                abi.decode(_params, (uint256, uint256, uint256));

            if (flashBorrowWethForRepay != 0) {
                if (wstethToSwapForRepay > _wsteth) {
                    revert CollateralExceedsWithdrawAmount(wstethToSwapForRepay, _wsteth);
                }

                // No aToken movement: the collateral stays in the forwarder's Aave account until
                // _executeUnwind has repaid the debt, at which point the forwarder withdraws it
                // itself. See _executeUnwind's @dev note for why pulling it here would revert.
                AAVE_POOL.flashLoanSimple(
                    address(this),
                    address(WETH),
                    flashBorrowWethForRepay,
                    abi.encode(OP_UNWIND, forwarder, _wsteth, wstethToSwapForRepay, minWethOutFromSwap),
                    AAVE_REFERRAL_CODE
                );

                // Return any collateral that was withdrawn but not swapped.
                uint256 leftoverWsteth = WSTETH.balanceOf(address(this));
                if (leftoverWsteth != 0) {
                    IERC20(address(WSTETH)).safeTransfer(forwarder, leftoverWsteth);
                }

                // Return any WETH the unwind over-recovered. Two things can leave WETH here: the
                // flash borrow may exceed the debt actually owed (Aave's repay caps at the debt, so
                // the surplus is never spent), and — the common case — the swap is deliberately
                // sized against worst-case slippage (see previewUnwind), so on better execution it
                // yields more than the flash loan owed. Between transactions this contract holds no
                // WETH of its own, and the whole unwind is atomic and non-reentrant, so the entire
                // balance here belongs to this exit. Sweeping it makes "the strategy retains
                // nothing" an unconditional post-condition rather than a slippage-dependent one.
                uint256 leftoverWeth = WETH.balanceOf(address(this));
                if (leftoverWeth != 0) {
                    WETH.safeTransfer(forwarder, leftoverWeth);
                }

                _checkHealthFactor(forwarder);
                emit LeverageUnwound(msgSender, flashBorrowWethForRepay, _wsteth);
            }
        }

        if (flashBorrowWethForRepay == 0) {
            callForwarder.doCall(
                address(AAVE_POOL),
                abi.encodeWithSelector(IAavePool.withdraw.selector, address(WSTETH), _wsteth, forwarder)
            );
        }

        AaveLeverageStrategyStorage storage $ = _getStorage();
        uint256 nonce = $.exitNonce[msgSender]++;
        requestId = keccak256(abi.encode(msgSender, _wsteth, nonce, block.timestamp));
        $.exitRequests[requestId] = ExitRequest({user: msgSender, wsteth: _wsteth, finalized: false});

        emit StrategyExitRequested(msgSender, requestId, _wsteth, _params);
    }

    function finalizeRequestExit(bytes32 requestId) external {
        AaveLeverageStrategyStorage storage $ = _getStorage();
        ExitRequest storage request = $.exitRequests[requestId];

        address msgSender = _msgSender();
        if (request.user == address(0)) revert ExitRequestNotFound(requestId);
        if (request.user != msgSender) revert NotExitRequestOwner(requestId, msgSender);
        if (request.finalized) revert ExitRequestAlreadyFinalized(requestId);

        request.finalized = true;

        emit StrategyExitFinalized(msgSender, requestId, request.wsteth);
    }

    function burnWsteth(uint256 _wstethToBurn) external {
        IStrategyCallForwarder callForwarder = _getOrCreateCallForwarder(_msgSender());
        callForwarder.doCall(address(WSTETH), abi.encodeWithSelector(WSTETH.approve.selector, POOL, _wstethToBurn));
        callForwarder.doCall(POOL, abi.encodeWithSelector(StvStETHPool.burnWsteth.selector, _wstethToBurn));
    }

    // =================================================================================
    // REQUEST WITHDRAWAL FROM POOL
    // =================================================================================

    function requestWithdrawalFromPool(address _recipient, uint256 _stvToWithdraw, uint256 _stethSharesToRebalance)
        external
        returns (uint256 requestId)
    {
        IStrategyCallForwarder callForwarder = _getOrCreateCallForwarder(_msgSender());

        bytes memory withdrawalData = callForwarder.doCall(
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

    /// @notice Live gross aWstETH collateral balance of the user's forwarder (does not net out debt).
    function wstethOf(address _user) external view returns (uint256) {
        return A_WSTETH.balanceOf(address(getStrategyCallForwarderAddress(_user)));
    }

    /// @notice Live outstanding variable-rate WETH debt of the user's forwarder.
    function debtWethOf(address _user) external view returns (uint256) {
        return DEBT_WETH.balanceOf(address(getStrategyCallForwarderAddress(_user)));
    }

    /// @notice Current Aave health factor (1e18-scaled) of the user's forwarder. type(uint256).max
    /// if the forwarder has no debt. This contract holds no price oracle of its own — callers
    /// wanting net wstETH exposure (gross collateral minus debt, converted to wstETH terms) can
    /// pass their own price to netWstethOf below.
    function healthFactorOf(address _user) external view returns (uint256 healthFactor) {
        (,,,,, healthFactor) = AAVE_POOL.getUserAccountData(address(getStrategyCallForwarderAddress(_user)));
    }

    /// @notice The user's net wstETH exposure: gross aWstETH collateral minus outstanding WETH debt
    /// converted to wstETH terms at a caller-supplied price. This is the netting counterpart to the
    /// deliberately-gross wstethOf — the strategy holds no price oracle of its own (see design note
    /// #1 and #4 in the contract NatSpec), so the WETH/wstETH price is a parameter, not read from a
    /// feed this contract trusts. A keeper or front-end supplies the price it prices the position at.
    /// @param _user The position owner.
    /// @param _wethPerWstethWad WETH value of one wstETH, 1e18-scaled (e.g. ~1.15e18). Must be nonzero.
    /// @return netWsteth Gross collateral minus debt-in-wstETH, floored at zero (an underwater
    /// position — debt worth more than collateral at this price — reports 0, not a negative number).
    /// The debt leg is rounded up so the figure never overstates what the user could actually reclaim.
    function netWstethOf(address _user, uint256 _wethPerWstethWad) external view returns (uint256 netWsteth) {
        if (_wethPerWstethWad == 0) revert ZeroArgument("_wethPerWstethWad");

        address forwarder = address(getStrategyCallForwarderAddress(_user));
        uint256 grossWsteth = A_WSTETH.balanceOf(forwarder);
        uint256 debtWeth = DEBT_WETH.balanceOf(forwarder);

        uint256 debtInWsteth = Math.mulDiv(debtWeth, 1e18, _wethPerWstethWad, Math.Rounding.Ceil);
        netWsteth = grossWsteth > debtInWsteth ? grossWsteth - debtInWsteth : 0;
    }

    /// @notice Sizes the swap leg of a leveraged unwind, removing the off-chain math a caller would
    /// otherwise have to do by hand to fill requestExitByWsteth's params. Given how much WETH debt
    /// you intend to flash-borrow and repay, returns how much wstETH to swap back to WETH to close
    /// that flash loan, plus the minimum WETH the swap must return.
    ///
    /// @dev Pure function of its arguments (it reads only Aave's flash-loan premium) — it does not
    /// look at the user's position, so it works for a partial or full unwind alike. For a full
    /// unwind, pass debtWethOf(user) as _flashBorrowWethForRepay. As with every other amount this
    /// strategy consumes, the price is caller-supplied rather than oracle-read (design note #1); the
    /// returned numbers are only as good as the price and slippage the caller feeds in.
    ///
    /// The caller then invokes:
    ///   requestExitByWsteth(
    ///       collateralToWithdraw,
    ///       abi.encode(_flashBorrowWethForRepay, wstethToSwapForRepay, minWethOutFromSwap)
    ///   )
    /// choosing collateralToWithdraw (>= wstethToSwapForRepay) themselves as their deleverage size.
    ///
    /// @param _flashBorrowWethForRepay WETH to flash-borrow and repay. Zero returns zeros (the plain
    /// no-swap withdraw path).
    /// @param _wethPerWstethWad WETH value of one wstETH, 1e18-scaled. Must be nonzero.
    /// @param _maxSlippageBps Total expected cost of the swap in bps — the DEX/adapter fee plus
    /// market impact. wstethToSwapForRepay is grossed up by this so the swap still clears the flash
    /// loan at the worst tolerated execution; set it too low and the swap reverts on its own slippage
    /// floor rather than settling badly. Must be < 100% (10_000 bps).
    /// @return wstethToSwapForRepay wstETH to swap to WETH, rounded up to cover the flash-loan debt
    /// plus its premium even at _maxSlippageBps worse execution than _wethPerWstethWad.
    /// @return minWethOutFromSwap Slippage floor for the swap: exactly the flash loan owed
    /// (borrow + premium), which is the least WETH the unwind must recover to stay whole.
    function previewUnwind(uint256 _flashBorrowWethForRepay, uint256 _wethPerWstethWad, uint256 _maxSlippageBps)
        external
        view
        returns (uint256 wstethToSwapForRepay, uint256 minWethOutFromSwap)
    {
        if (_wethPerWstethWad == 0) revert ZeroArgument("_wethPerWstethWad");
        if (_maxSlippageBps >= BPS_DENOMINATOR) revert SlippageTooHigh(_maxSlippageBps);
        if (_flashBorrowWethForRepay == 0) return (0, 0);

        // Match Aave's own flooring of the premium so `owed` equals what the pool will pull back.
        uint256 premium = (_flashBorrowWethForRepay * AAVE_POOL.FLASHLOAN_PREMIUM_TOTAL()) / BPS_DENOMINATOR;
        uint256 owed = _flashBorrowWethForRepay + premium;
        minWethOutFromSwap = owed;

        // Effective price the swap is assumed to realize after slippage; flooring it is the
        // conservative direction (a lower assumed price demands more wstETH in, never less).
        uint256 effectivePriceWad = (_wethPerWstethWad * (BPS_DENOMINATOR - _maxSlippageBps)) / BPS_DENOMINATOR;
        if (effectivePriceWad == 0) revert ZeroArgument("_wethPerWstethWad");

        // wstETH whose WETH value at the effective price is at least `owed`. Rounded up so we never
        // swap fractionally too little to close the loan.
        wstethToSwapForRepay = Math.mulDiv(owed, 1e18, effectivePriceWad, Math.Rounding.Ceil);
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
    // RECOVERY HELPERS
    // =================================================================================

    function safeTransferERC20(address _token, address _recipient, uint256 _amount) external {
        if (_token == address(0)) revert ZeroArgument("_token");
        if (_recipient == address(0)) revert ZeroArgument("_recipient");
        if (_amount == 0) revert ZeroArgument("_amount");

        IStrategyCallForwarder callForwarder = _getOrCreateCallForwarder(_msgSender());
        callForwarder.safeTransferERC20(_token, _recipient, _amount);
    }

    function safeTransferETH(address _recipient, uint256 _amount) external {
        if (_recipient == address(0)) revert ZeroArgument("_recipient");
        if (_amount == 0) revert ZeroArgument("_amount");

        IStrategyCallForwarder callForwarder = _getOrCreateCallForwarder(_msgSender());
        callForwarder.sendValue(payable(_recipient), _amount);
    }

    // =================================================================================
    // INTERNAL
    // =================================================================================

    function _checkHealthFactor(address forwarder) internal view {
        (,,,,, uint256 healthFactor) = AAVE_POOL.getUserAccountData(forwarder);
        if (healthFactor < MIN_HEALTH_FACTOR_WAD) {
            revert UnsafeHealthFactor(healthFactor, MIN_HEALTH_FACTOR_WAD);
        }
    }
}
