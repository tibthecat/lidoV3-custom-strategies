// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {IStrategyCallForwarder} from "src/interfaces/IStrategyCallForwarder.sol";
import {Call} from "src/interfaces/lending/ILendingVenueAdapter.sol";

interface IClaimRewards {
    function claimRewards(address user, Call[] calldata calls, address[] calldata tokensToSweep) external;
}

/**
 * @title MockMaliciousDistributor
 * @notice A distributor that, once allowlisted, tries to turn its one permitted call into control
 *         over the caller's position.
 * @dev The forwarder is the `msg.sender` of every call this contract receives, so these are the two
 *      escalations actually available to an allowlisted target: order the forwarder around
 *      directly, or re-enter the strategy. Both are expected to fail — the first on the forwarder's
 *      `onlyOwner`, the second on `nonReentrant`.
 *
 *      The third and only genuinely reachable drain — an admin allowlisting a target whose function
 *      acts on `msg.sender`'s position, e.g. `(aavePool, withdraw)` — needs no malicious contract at
 *      all and is tested directly against the real venue mock. That one is stopped by the
 *      `wstethOf` post-condition rather than by any allowlist check, which is exactly why both
 *      controls are required.
 */
contract MockMaliciousDistributor {
    /// @notice Tries to order the calling forwarder to hand `token` to `thief`.
    function claimAndOrderForwarder(address token, address thief, uint256 amount) external {
        IStrategyCallForwarder(msg.sender).safeTransferERC20(token, thief, amount);
    }

    /// @notice Tries to re-enter the strategy's claim entry point mid-claim.
    function claimAndReenter(address strategy, address user) external {
        IClaimRewards(strategy).claimRewards(user, new Call[](0), new address[](0));
    }
}
