// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Call} from "src/interfaces/lending/ILendingVenueAdapter.sol";
import {MockERC20} from "test/mocks/MockERC20.sol";

import {SetupLendingRouter} from "test/unit/lending-router/SetupLendingRouter.sol";
import {MockMaliciousDistributor} from "./MockMaliciousDistributor.sol";
import {MockRewardDistributor} from "./MockRewardDistributor.sol";

/**
 * @title SetupRewardClaims
 * @notice Extends the lending-router harness with a reward token, a Merkl-shaped distributor and a
 *         malicious one, plus REWARD_MANAGER_ROLE on `owner`.
 * @dev The allowlists are deliberately left EMPTY here — that is the shipped default, and every
 *      happy-path test opts in explicitly so the tests read the same way the deploy runbook does.
 */
abstract contract SetupRewardClaims is SetupLendingRouter {
    MockERC20 public rewardToken;
    MockRewardDistributor public distributor;
    MockMaliciousDistributor public malicious;

    address public thief;

    bytes4 internal constant CLAIM_SELECTOR = MockRewardDistributor.claim.selector;
    bytes4 internal constant SWEEP_TO_SELECTOR = MockRewardDistributor.sweepTo.selector;

    uint256 internal constant REWARD_AMOUNT = 7 ether;

    function setUp() public virtual override {
        super.setUp();

        thief = makeAddr("thief");

        rewardToken = new MockERC20("Reward", "RWD");
        distributor = new MockRewardDistributor(rewardToken);
        malicious = new MockMaliciousDistributor();

        bytes32 rewardManagerRole = strategy.REWARD_MANAGER_ROLE();
        vm.prank(owner);
        strategy.grantRole(rewardManagerRole, owner);
    }

    /// @dev Opts the standard distributor+token into both allowlists.
    function _allowStandardClaim() internal {
        vm.startPrank(owner);
        strategy.allowClaimTarget(address(distributor), CLAIM_SELECTOR, true);
        strategy.setRewardTokenAllowed(address(rewardToken), true);
        vm.stopPrank();
    }

    /// @dev A one-call claim of `amount` against `target`, carrying a dummy Merkle proof so the
    ///      calldata has a realistic shape. Nothing on-chain verifies the proof — by design.
    function _claimCallsTo(address target, uint256 amount) internal pure returns (Call[] memory calls) {
        bytes32[] memory proof = new bytes32[](1);
        proof[0] = keccak256("proof");

        calls = new Call[](1);
        calls[0] = Call({
            target: target,
            data: abi.encodeWithSelector(MockRewardDistributor.claim.selector, amount, proof)
        });
    }

    function _oneToken(address token) internal pure returns (address[] memory tokens) {
        tokens = new address[](1);
        tokens[0] = token;
    }
}
