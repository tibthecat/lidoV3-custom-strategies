// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MockERC20} from "test/mocks/MockERC20.sol";

/**
 * @title MockRewardDistributor
 * @notice Stands in for a Merkl-style distributor: pays an ERC-20 to `msg.sender` on a claim call.
 * @dev Pays the CALLER, mirroring the real thing — Merkl's `Distributor._claim` authorizes when
 *      `msg.sender == user`, and in our flow the caller is the user's StrategyCallForwarder, which
 *      is also the address that appears in the Merkle tree. Rewards therefore land at the forwarder
 *      and are swept from there.
 *
 *      `claim` takes a dummy proof argument so the tests exercise realistic calldata; nothing
 *      verifies it, which is the point — proofs are an off-chain concern.
 */
contract MockRewardDistributor {
    MockERC20 public immutable REWARD;

    constructor(MockERC20 reward_) {
        REWARD = reward_;
    }

    /// @notice The allowlisted claim function.
    function claim(uint256 amount, bytes32[] calldata /* proof */ ) external {
        REWARD.mint(msg.sender, amount);
    }

    /// @notice A second, NOT-allowlisted function on the same contract. Exists to prove the
    ///         allowlist is keyed on `(target, selector)` and not on the target alone.
    function sweepTo(address token, address recipient, uint256 amount) external {
        IERC20(token).transferFrom(msg.sender, recipient, amount);
    }
}
