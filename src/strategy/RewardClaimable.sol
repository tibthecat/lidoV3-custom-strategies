// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {
    AccessControlEnumerableUpgradeable
} from "@openzeppelin/contracts-upgradeable/access/extensions/AccessControlEnumerableUpgradeable.sol";
import {ReentrancyGuardUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/ReentrancyGuardUpgradeable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IStrategyCallForwarder} from "src/interfaces/IStrategyCallForwarder.sol";
import {Call} from "src/interfaces/lending/ILendingVenueAdapter.sol";

/**
 * @title RewardClaimable
 * @notice Opt-in mixin letting anyone claim external incentives that accrue to a user's
 *         StrategyCallForwarder and are NOT part of the position's wstETH balance — Merkl
 *         campaigns, EigenLayer EIGEN incentives, curator/venue reward programmes — and sweep them
 *         to the user's own address.
 *
 * @dev Why this is dangerous and how it is contained. A claim path is structurally "let an
 *      arbitrary caller make an arbitrary call from the forwarder", which is precisely what the
 *      forwarder's narrow `doCall`/`safeTransferERC20` interface exists to prevent. Two independent
 *      controls are therefore both mandatory, and neither is sufficient alone:
 *
 *        1. An admin allowlist of `(target, selector)` PAIRS, not bare targets. A reward
 *           distributor is a general contract and typically exposes far more than a claim function,
 *           so allowlisting an address wholesale would hand over every method it has. Protected
 *           addresses (the pool/stv token, wstETH, stETH, the withdrawal queue, the venue adapters
 *           and their position tokens, this strategy itself) are rejected at allowlist-ADD time —
 *           and re-checked at call time, because a venue registered after a target was allowlisted
 *           would otherwise slip through the add-time check.
 *
 *        2. A post-condition over the whole operation: `wstethOf(user)` must not decrease, no
 *           protected token's balance at the forwarder may decrease, and the forwarder's ETH
 *           balance may not decrease. `wstethOf` alone is deliberately not enough — it sums only
 *           live venue positions, so between `requestExitByWsteth` and `burnWsteth` a user's whole
 *           position sits as raw wstETH at the forwarder where `wstethOf` reads zero. That is
 *           exactly the window an attacker would pick, hence `_protectedTokens()`.
 *
 *      Claiming is permissionless and proceeds always go to `user`, never to the caller: the caller
 *      pays gas and the user receives the tokens, so there is no griefing vector worth a role, and
 *      permissionlessness is what lets an operator batch-claim on users' behalf.
 *
 *      Merkle proofs and claim calldata come from off-chain and are passed in by the caller. This
 *      contract validates the pair and the post-condition; it does not construct or verify proofs.
 *
 *      The call is issued BY the forwarder (`fwd.doCall`), which matters for real distributors:
 *      Merkl's `Distributor._claim` authorizes a claim when `msg.sender == user`, and the forwarder
 *      is both the address in the Merkle tree and the caller, so no operator registration and no
 *      signature is required. Rewards land at the forwarder and are then swept.
 *
 *      ERC-20 ONLY. `StrategyCallForwarder` implements neither `onERC721Received` nor
 *      `onERC1155Received`, so a campaign paying an NFT or a 1155 via `_safeMint`/`safeTransferFrom`
 *      cannot pay a forwarder at all. Such campaigns are out of scope; there is nothing to claim.
 *
 *      Storage is ERC-7201 namespaced because this mixin is inherited into strategies deployed
 *      behind OssifiableProxy, where a plain slot would collide.
 */
abstract contract RewardClaimable is AccessControlEnumerableUpgradeable, ReentrancyGuardUpgradeable {
    // ================================================================================
    // CONSTANTS / ROLES
    // ================================================================================

    /// @notice Role (the pool timelock) that manages the claim-target and reward-token allowlists.
    /// @dev Nothing in src/ grants this role — the timelock is DEFAULT_ADMIN_ROLE and grants it
    /// explicitly post-deploy, exactly as it does for the venue registry role. See the deploy doc.
    bytes32 public constant REWARD_MANAGER_ROLE = keccak256("REWARD_MANAGER_ROLE");

    // ================================================================================
    // STORAGE
    // ================================================================================

    /// @custom:storage-location erc7201:pool.storage.RewardClaimable
    struct RewardClaimableStorage {
        mapping(address target => mapping(bytes4 selector => bool allowed)) claimTargets;
        mapping(address token => bool allowed) rewardTokens;
        /// @dev Number of selectors currently allowlisted on a target. Selectors are not
        /// enumerable, so this is how an inheriting strategy can ask "is this address allowlisted
        /// for anything at all" before letting it become a protected address (see
        /// `isClaimTargetAllowedForAny`).
        mapping(address target => uint256 count) allowedSelectorCount;
    }

    // keccak256(abi.encode(uint256(keccak256("pool.storage.RewardClaimable")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant REWARD_CLAIMABLE_STORAGE_LOCATION =
        0xe172ddcfe9cb0a33b36b00e4365f5fe42c6ab3a473250bff71ff98cbb0551d00;

    function _getRewardClaimableStorage() private pure returns (RewardClaimableStorage storage $) {
        assembly {
            $.slot := REWARD_CLAIMABLE_STORAGE_LOCATION
        }
    }

    // ================================================================================
    // ERRORS
    // ================================================================================

    error RewardZeroArgument(string name);
    error ProtectedAddress(address target);
    error TargetHasNoCode(address target);
    error ClaimTargetNotAllowed(address target, bytes4 selector);
    error RewardTokenNotAllowed(address token);
    error CalldataTooShort(uint256 length);
    error ForwarderNotDeployed(address user);
    error ClaimArrayLengthMismatch();
    error PositionValueLoss(address user, uint256 before, uint256 afterValue);
    error ProtectedBalanceLoss(address user, address token, uint256 before, uint256 afterValue);

    // ================================================================================
    // EVENTS
    // ================================================================================

    event ClaimTargetSet(address indexed target, bytes4 indexed selector, bool allowed);
    event RewardTokenSet(address indexed token, bool allowed);
    event RewardClaimed(address indexed user, address indexed caller, address indexed token, uint256 amount);

    // ================================================================================
    // HOOKS THE INHERITING STRATEGY MUST IMPLEMENT
    // ================================================================================

    /**
     * @notice Live wstETH the user holds in the strategy. Already implemented by every strategy;
     *         declared here because it is the subject of the claim post-condition.
     */
    function wstethOf(address user) public view virtual returns (uint256);

    /**
     * @notice The user's forwarder IF it has already been deployed, else `address(0)`.
     * @dev Must NOT deploy as a side effect — forwarder addresses are CREATE2-deterministic and a
     *      claim for a user who never supplied must revert cleanly rather than materialise an empty
     *      forwarder. Implement by reading the registry's lazy-deploy mapping, not by predicting.
     */
    function _existingCallForwarder(address user) internal view virtual returns (address);

    /**
     * @notice Addresses that may never be a claim target or a swept reward token.
     * @dev Must cover at minimum the pool (which IS the stv token), wstETH, stETH, the withdrawal
     *      queue, this strategy, and every registered venue adapter and venue position token.
     */
    function _isProtectedAddress(address account) internal view virtual returns (bool);

    /**
     * @notice Tokens whose forwarder balance must not decrease across a claim.
     * @dev Typically [wstETH, stv/pool, stETH]. These are the assets a user's position can sit in
     *      at the forwarder while `wstethOf` reads zero.
     */
    function _protectedTokens() internal view virtual returns (address[] memory);

    // ================================================================================
    // ADMIN (REWARD_MANAGER_ROLE)
    // ================================================================================

    /**
     * @notice Allows or disallows calling `selector` on `target` from a user's forwarder.
     * @dev Adding is refused for protected addresses, for this strategy, and for targets with no
     *      code. Removal is always permitted and performs no checks, so a mistake is always
     *      reversible even if the target later becomes protected.
     */
    function allowClaimTarget(address target, bytes4 selector, bool allowed) external onlyRole(REWARD_MANAGER_ROLE) {
        if (allowed) {
            if (target == address(0)) revert RewardZeroArgument("target");
            if (_isProtectedAddress(target)) revert ProtectedAddress(target);
            if (target.code.length == 0) revert TargetHasNoCode(target);
        }

        RewardClaimableStorage storage $ = _getRewardClaimableStorage();
        if ($.claimTargets[target][selector] != allowed) {
            $.claimTargets[target][selector] = allowed;
            if (allowed) {
                ++$.allowedSelectorCount[target];
            } else {
                --$.allowedSelectorCount[target];
            }
        }
        emit ClaimTargetSet(target, selector, allowed);
    }

    /**
     * @notice Allows or disallows sweeping `token` from a forwarder to its user.
     * @dev Adding is refused for protected addresses. Removal is always permitted.
     */
    function setRewardTokenAllowed(address token, bool allowed) external onlyRole(REWARD_MANAGER_ROLE) {
        if (allowed) {
            if (token == address(0)) revert RewardZeroArgument("token");
            if (_isProtectedAddress(token)) revert ProtectedAddress(token);
        }
        _getRewardClaimableStorage().rewardTokens[token] = allowed;
        emit RewardTokenSet(token, allowed);
    }

    // ================================================================================
    // CLAIMING (permissionless)
    // ================================================================================

    /**
     * @notice Executes allowlisted claim calls from `user`'s forwarder, then sweeps the full
     *         forwarder balance of each allowlisted token in `tokensToSweep` to `user`.
     * @dev Callable by anyone; proceeds always go to `user`. Reverts if `user` has no deployed
     *      forwarder. See the contract NatSpec for the two controls this enforces.
     * @param user The position owner. Rewards are swept to this address.
     * @param calls Off-chain-built claim calls (Merkle proofs included in the calldata).
     * @param tokensToSweep Reward tokens to move from the forwarder to `user`.
     */
    function claimRewards(address user, Call[] calldata calls, address[] calldata tokensToSweep) external nonReentrant {
        _claimRewards(user, calls, tokensToSweep);
    }

    /**
     * @notice Batch form of `claimRewards`, one entry per user.
     * @dev ALL-OR-NOTHING: any user's claim reverting reverts the whole batch. A keeper's partial
     *      failure is therefore loud rather than silently skipped, and no user is left half-claimed.
     */
    function claimRewardsBatch(address[] calldata users, Call[][] calldata calls, address[][] calldata tokensToSweep)
        external
        nonReentrant
    {
        if (users.length != calls.length || users.length != tokensToSweep.length) {
            revert ClaimArrayLengthMismatch();
        }
        for (uint256 i = 0; i < users.length; ++i) {
            _claimRewards(users[i], calls[i], tokensToSweep[i]);
        }
    }

    function _claimRewards(address user, Call[] calldata calls, address[] calldata tokensToSweep) internal {
        if (user == address(0)) revert RewardZeroArgument("user");

        address fwd = _existingCallForwarder(user);
        if (fwd == address(0)) revert ForwarderNotDeployed(user);

        RewardClaimableStorage storage $ = _getRewardClaimableStorage();

        // --- snapshot the position before any external call ---
        uint256 wstethBefore = wstethOf(user);
        address[] memory protectedTokens = _protectedTokens();
        uint256[] memory protectedBefore = new uint256[](protectedTokens.length);
        for (uint256 i = 0; i < protectedTokens.length; ++i) {
            protectedBefore[i] = IERC20(protectedTokens[i]).balanceOf(fwd);
        }
        uint256 ethBefore = fwd.balance;

        // --- the claim calls ---
        for (uint256 i = 0; i < calls.length; ++i) {
            address target = calls[i].target;
            bytes calldata data = calls[i].data;

            if (data.length < 4) revert CalldataTooShort(data.length);
            // The forwarder itself is never a legitimate target: calling it would re-enter the
            // very interface this allowlist exists to constrain.
            if (target == fwd) revert ProtectedAddress(target);
            // Re-checked here, not only at allowlist-add time, so a venue registered after a target
            // was allowlisted cannot turn a stale entry into a position drain.
            if (_isProtectedAddress(target)) revert ProtectedAddress(target);

            bytes4 selector = bytes4(data[:4]);
            if (!$.claimTargets[target][selector]) revert ClaimTargetNotAllowed(target, selector);

            IStrategyCallForwarder(fwd).doCall(target, data);
        }

        // --- sweep to the user ---
        for (uint256 i = 0; i < tokensToSweep.length; ++i) {
            address token = tokensToSweep[i];
            if (_isProtectedAddress(token)) revert ProtectedAddress(token);
            if (!$.rewardTokens[token]) revert RewardTokenNotAllowed(token);

            uint256 amount = IERC20(token).balanceOf(fwd);
            if (amount == 0) continue; // some tokens revert on zero-value transfers

            IStrategyCallForwarder(fwd).safeTransferERC20(token, user, amount);
            emit RewardClaimed(user, _msgSender(), token, amount);
        }

        // --- post-conditions over the whole operation ---
        uint256 wstethAfter = wstethOf(user);
        if (wstethAfter < wstethBefore) revert PositionValueLoss(user, wstethBefore, wstethAfter);

        for (uint256 i = 0; i < protectedTokens.length; ++i) {
            uint256 balanceAfter = IERC20(protectedTokens[i]).balanceOf(fwd);
            if (balanceAfter < protectedBefore[i]) {
                revert ProtectedBalanceLoss(user, protectedTokens[i], protectedBefore[i], balanceAfter);
            }
        }
        if (fwd.balance < ethBefore) revert PositionValueLoss(user, ethBefore, fwd.balance);
    }

    // ================================================================================
    // VIEWS
    // ================================================================================

    /// @notice Whether `selector` may be called on `target` from a user's forwarder.
    function isClaimTargetAllowed(address target, bytes4 selector) external view returns (bool) {
        return _getRewardClaimableStorage().claimTargets[target][selector];
    }

    /// @notice Whether `token` may be swept from a forwarder to its user.
    function isRewardTokenAllowed(address token) public view returns (bool) {
        return _getRewardClaimableStorage().rewardTokens[token];
    }

    /// @notice Whether `target` has ANY selector currently allowlisted.
    /// @dev Lets an inheriting strategy refuse to make an already-allowlisted address protected
    ///     (e.g. registering a venue whose position token is an allowlisted claim target), turning
    ///     an otherwise silent stale entry into a loud failure at registration time.
    function isClaimTargetAllowedForAny(address target) public view returns (bool) {
        return _getRewardClaimableStorage().allowedSelectorCount[target] != 0;
    }
}
