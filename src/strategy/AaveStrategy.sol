// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {AllowList} from "src/AllowList.sol";
import {StvStETHPool} from "src/StvStETHPool.sol";
import {StrategyCallForwarderRegistry} from "src/strategy/StrategyCallForwarderRegistry.sol";
import {IStrategyCallForwarder} from "src/interfaces/IStrategyCallForwarder.sol";
import {FeaturePausable} from "src/utils/FeaturePausable.sol";
import {IStrategy} from "src/interfaces/IStrategy.sol";
import {IWstETH} from "src/interfaces/core/IWstETH.sol";

interface IAavePool {
    function supply(address asset, uint256 amount, address onBehalfOf, uint16 referralCode) external;
    function withdraw(address asset, uint256 amount, address to) external returns (uint256);
}

/**
 * @title AaveStrategy
 * @notice Minimal supply-only strategy: mints wstETH from the pool and supplies it to Aave v3,
 *         holding aTokens in the user's per-account StrategyCallForwarder.
 * @dev Phase 1 of the roadmap — no borrow/leverage, no exit path yet (requestExitByWsteth /
 *      finalizeRequestExit / burnWsteth are still stubs). Mirrors MellowStrategy's
 *      AllowList + FeaturePausable + StrategyCallForwarderRegistry wiring so the admin/pause
 *      machinery Factory.sol relies on (via initialize()) actually works.
 */
contract AaveStrategy is IStrategy, AllowList, FeaturePausable, StrategyCallForwarderRegistry {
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

    // ================================================================================
    // STORAGE
    // ================================================================================

    /// @dev NOTE: records wstETH amount minted-and-supplied at supply time, not the live aToken
    /// balance. aTokens rebase with accrued interest, so this under-reports the real redeemable
    /// amount once any yield accrues. Acceptable for Phase 1 (no meaningful yield expected on a
    /// supply-only position); Phase 2's exit accounting must reconcile against Aave's actual
    /// withdraw() return value rather than trusting this mapping as ground truth.
    mapping(address user => uint256 wsteth) internal _suppliedWsteth;

    // ================================================================================
    // ERRORS
    // ================================================================================

    error ZeroArgument(string name);
    error SupplyFailed();

    // ================================================================================
    // CONSTRUCTOR / INITIALIZER
    // ================================================================================

    constructor(
        bytes32 strategyId_,
        address strategyCallForwarderImpl_,
        address pool_,
        address aavePool_,
        bool allowListEnabled_
    ) StrategyCallForwarderRegistry(strategyId_, strategyCallForwarderImpl_) AllowList(allowListEnabled_) {
        if (pool_ == address(0)) revert ZeroArgument("pool");
        if (aavePool_ == address(0)) revert ZeroArgument("aavePool");

        POOL = pool_;
        WSTETH = IWstETH(address(StvStETHPool(payable(pool_)).WSTETH()));
        AAVE_POOL = IAavePool(aavePool_);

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
                abi.encodeWithSelector(AAVE_POOL.supply.selector, address(WSTETH), wstethToMint, address(fwd), uint16(0))
            );
            _suppliedWsteth[user] += wstethToMint;
        }

        emit StrategySupplied(user, referral, msg.value, stv, wstethToMint, params);
    }

    // ================================================================================
    // VIEWS
    // ================================================================================

    function wstethOf(address user) external view returns (uint256) {
        return _suppliedWsteth[user];
    }

    function stvOf(address user) external view returns (uint256) {
        return StvStETHPool(payable(POOL)).balanceOf(address(getStrategyCallForwarderAddress(user)));
    }

    function mintedStethSharesOf(address user) external view returns (uint256) {
        return StvStETHPool(payable(POOL)).mintedStethSharesOf(address(getStrategyCallForwarderAddress(user)));
    }

    function remainingMintingCapacitySharesOf(address user, uint256 ethToFund) external view returns (uint256) {
        return StvStETHPool(payable(POOL)).remainingMintingCapacitySharesOf(
            address(getStrategyCallForwarderAddress(user)), ethToFund
        );
    }

    // ================================================================================
    // EXIT PATH — Phase 2, still stubbed
    // ================================================================================

    function requestExitByWsteth(uint256, bytes calldata) external pure returns (bytes32) {
        revert("AaveStrategy: exit not implemented yet");
    }

    function finalizeRequestExit(bytes32) external pure {
        revert("AaveStrategy: exit not implemented yet");
    }

    function burnWsteth(uint256) external pure {
        revert("AaveStrategy: exit not implemented yet");
    }
}
