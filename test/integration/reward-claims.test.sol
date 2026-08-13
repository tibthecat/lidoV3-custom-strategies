// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {StvStrategyPoolHarness} from "test/utils/StvStrategyPoolHarness.sol";

import {StvStETHPool} from "../../src/StvStETHPool.sol";
import {LendingRouterStrategyFactory} from "../../src/factories/LendingRouterStrategyFactory.sol";
import {IStrategy} from "../../src/interfaces/IStrategy.sol";
import {Call} from "../../src/interfaces/lending/ILendingVenueAdapter.sol";
import {LendingRouterStrategy} from "../../src/strategy/LendingRouterStrategy.sol";
import {RewardClaimable} from "../../src/strategy/RewardClaimable.sol";
import {AaveVenueAdapter} from "../../src/strategy/adapters/AaveVenueAdapter.sol";

import {MockERC20} from "test/mocks/MockERC20.sol";

interface IMerklDistributor {
    struct MerkleTree {
        bytes32 merkleRoot;
        bytes32 ipfsHash;
    }

    function tree() external view returns (bytes32 merkleRoot, bytes32 ipfsHash);
    function getMerkleRoot() external view returns (bytes32);
    function updateTree(MerkleTree calldata tree_) external;
    function disputer() external view returns (address);
    function endOfDisputePeriod() external view returns (uint48);
    function accessControlManager() external view returns (address);
    function claim(
        address[] calldata users,
        address[] calldata tokens,
        uint256[] calldata amounts,
        bytes32[][] calldata proofs
    ) external;
    function claimed(address user, address token)
        external
        view
        returns (uint208 amount, uint48 timestamp, bytes32 merkleRoot);
}

interface IAccessControlManager {
    function isGovernor(address admin) external view returns (bool);
}

/**
 * @title RewardClaimsIntegrationTest
 * @notice Mainnet-fork test of RewardClaimable against the **real, live Merkl Distributor**
 *         (0x3Ef3…d9Ae), the same contract Merkl's wstETH campaigns pay out through.
 *
 * @dev What this proves that the unit tests cannot. The unit suite claims from a mock distributor,
 *      so it validates our side of the contract only. The open question was always whether a real
 *      Merkl claim works when the recipient is a *contract* — specifically whether it needs an
 *      operator registration or a signature from the recipient, which the forwarder could not
 *      provide. Reading `Distributor._claim` says no: it authorises on `msg.sender == user`, and in
 *      our flow the user's StrategyCallForwarder is both the address in the Merkle tree and the
 *      caller (`fwd.doCall`). This test executes that against the deployed bytecode rather than
 *      trusting the read.
 *
 *      Two things are simulated, and neither is the thing under test:
 *
 *        1. **The tree.** Our forwarder is a CREATE2 address that has never appeared in a Merkl
 *           campaign, so no real proof for it exists. The test builds a two-leaf tree containing the
 *           forwarder and installs it through the Distributor's own `updateTree`, with
 *           `isGovernor` mocked so the call is authorised. Everything downstream — leaf hashing,
 *           sorted-pair proof verification, the dispute-period gate on `getMerkleRoot()`, the
 *           cumulative `claimed[user][token]` accounting, the transfer — is the real contract's.
 *
 *        2. **The reward token** is a MockERC20 minted into the Distributor. A real campaign token
 *           would pin the test to one campaign's lifetime and add a `deal`-on-a-proxy dependency for
 *           no extra coverage: the Distributor moves it with a plain `safeTransfer` either way.
 *
 *      Run: just -E .env.mainnet.local test-integration reward-claims.test.sol
 */
contract RewardClaimsIntegrationTest is StvStrategyPoolHarness {
    address public constant WSTETH = 0x7f39C581F595B53c5cb19bD0b3f8dA6c935E2Ca0;
    address public constant AAVE_POOL = 0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2;
    address public constant A_WSTETH = 0x0B925eD163218f6662a35e0f0371Ac234f9E9371;

    /// @notice Merkl's Distributor, deployed at this address on Ethereum and most other chains.
    address public constant MERKL_DISTRIBUTOR = 0x3Ef3D8bA38EBe18DB133cEc108f4D14CE00Dd9Ae;

    uint16 internal constant VENUE_AAVE = 0;

    uint256 internal constant REWARD_AMOUNT = 123.456 ether;

    LendingRouterStrategy public router;
    StvStETHPool public pool;
    IMerklDistributor public merkl;
    MockERC20 public rewardToken;

    WrapperContext public ctx;

    bytes4 internal constant MERKL_CLAIM_SELECTOR = IMerklDistributor.claim.selector;

    function isValidBlock() internal view returns (bool) {
        return block.chainid == 1 && block.number >= 24684689;
    }

    /// @dev Single venue (real Aave v3 wstETH) — this test is about the claim path, not routing.
    function _selectStrategyFactory(StrategyKind strategyKind, bytes memory deployParams)
        internal
        override
        returns (address strategyFactoryAddress, bytes memory strategyDeployBytes)
    {
        if (strategyKind != StrategyKind.LENDING_ROUTER) {
            return super._selectStrategyFactory(strategyKind, deployParams);
        }

        address[] memory adapters = new address[](1);
        adapters[0] = address(new AaveVenueAdapter(address(wsteth), AAVE_POOL, A_WSTETH));

        strategyDeployBytes = abi.encode(false, adapters, VENUE_AAVE);
        strategyFactoryAddress = address(new LendingRouterStrategyFactory());
    }

    function _grantStrategyRoleViaTimelock(bytes32 role, address account) internal {
        bytes memory data = abi.encodeWithSignature("grantRole(bytes32,address)", role, account);
        vm.startPrank(NODE_OPERATOR);
        ctx.timelock.schedule(address(router), 0, data, bytes32(0), bytes32(0), 0);
        ctx.timelock.execute(address(router), 0, data, bytes32(0), bytes32(0));
        vm.stopPrank();
    }

    function setUp() public {
        if (!isValidBlock()) vm.skip(true);
        _initializeCore();

        ctx = _deployStvStETHPool(true, 0, 0, StrategyKind.LENDING_ROUTER, "");
        pool = StvStETHPool(payable(ctx.pool));
        strategy = IStrategy(ctx.strategy);
        router = LendingRouterStrategy(payable(ctx.strategy));

        _grantStrategyRoleViaTimelock(router.SUPPLY_RESUME_ROLE(), NODE_OPERATOR);
        _grantStrategyRoleViaTimelock(router.REWARD_MANAGER_ROLE(), NODE_OPERATOR);

        vm.prank(NODE_OPERATOR);
        router.resumeSupply();

        merkl = IMerklDistributor(MERKL_DISTRIBUTOR);
        rewardToken = new MockERC20("Merkl Campaign Reward", "MCR");

        assertGt(MERKL_DISTRIBUTOR.code.length, 0, "Merkl Distributor is not deployed at this fork block");
    }

    // ================================================================================
    // HELPERS
    // ================================================================================

    function _fwd(address user) internal view returns (address) {
        return address(router.getStrategyCallForwarderAddress(user));
    }

    function _supply(address user, uint256 eth) internal returns (uint256 minted) {
        core.increaseBufferedEther(steth.totalSupply() * 1 / 100);
        minted = pool.remainingMintingCapacitySharesOf(_fwd(user), eth);
        vm.prank(user);
        router.supply{value: eth}(address(0), minted, abi.encode(VENUE_AAVE));
    }

    /// @dev Merkl's leaf: keccak256(abi.encode(user, token, cumulativeAmount)).
    function _leaf(address user, address token, uint256 amount) internal pure returns (bytes32) {
        return keccak256(abi.encode(user, token, amount));
    }

    /// @dev Merkl combines sorted pairs with abi.encode (not encodePacked) — mirror it exactly.
    function _hashPair(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        return a < b ? keccak256(abi.encode(a, b)) : keccak256(abi.encode(b, a));
    }

    /**
     * @dev Installs a two-leaf tree whose first leaf credits `user` with `amount` of `rewardToken`,
     *      funds the Distributor, and warps past the dispute period so `getMerkleRoot()` returns it.
     * @return proof The sibling-only proof for the user's leaf.
     */
    function _installTreeCrediting(address user, uint256 amount) internal returns (bytes32[] memory proof) {
        bytes32 userLeaf = _leaf(user, address(rewardToken), amount);
        // Any second leaf; its only job is to give the tree a sibling.
        bytes32 siblingLeaf = _leaf(address(0xdead), address(rewardToken), 1);

        proof = new bytes32[](1);
        proof[0] = siblingLeaf;

        IMerklDistributor.MerkleTree memory newTree =
            IMerklDistributor.MerkleTree({merkleRoot: _hashPair(userLeaf, siblingLeaf), ipfsHash: keccak256("ipfs")});

        // Authorise this test as a governor for the duration of the update. Only the ACL answer is
        // faked; `updateTree` itself, and every check inside it, is the real contract's.
        address acl = merkl.accessControlManager();
        vm.mockCall(
            acl, abi.encodeWithSelector(IAccessControlManager.isGovernor.selector, address(this)), abi.encode(true)
        );
        merkl.updateTree(newTree);
        vm.clearMockedCalls();

        // A freshly posted tree is not live until its dispute window closes.
        assertTrue(merkl.getMerkleRoot() != newTree.merkleRoot, "tree should not be live before the dispute period");
        vm.warp(block.timestamp + 30 days);
        assertEq(merkl.getMerkleRoot(), newTree.merkleRoot, "tree did not become live");

        rewardToken.mint(MERKL_DISTRIBUTOR, amount);
    }

    /// @dev The claim call the caller would build off-chain from Merkl's API.
    function _merklClaimCalls(address user, uint256 amount, bytes32[] memory proof)
        internal
        view
        returns (Call[] memory calls)
    {
        address[] memory users = new address[](1);
        users[0] = user;
        address[] memory tokens = new address[](1);
        tokens[0] = address(rewardToken);
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = amount;
        bytes32[][] memory proofs = new bytes32[][](1);
        proofs[0] = proof;

        calls = new Call[](1);
        calls[0] = Call({
            target: MERKL_DISTRIBUTOR,
            data: abi.encodeWithSelector(IMerklDistributor.claim.selector, users, tokens, amounts, proofs)
        });
    }

    function _allowMerkl() internal {
        vm.startPrank(NODE_OPERATOR);
        router.allowClaimTarget(MERKL_DISTRIBUTOR, MERKL_CLAIM_SELECTOR, true);
        router.setRewardTokenAllowed(address(rewardToken), true);
        vm.stopPrank();
    }

    function _oneToken() internal view returns (address[] memory tokens) {
        tokens = new address[](1);
        tokens[0] = address(rewardToken);
    }

    // ================================================================================
    // TESTS
    // ================================================================================

    /// @notice The headline: a real Merkl claim for a contract recipient, with no operator
    ///         registration and no signature, followed by our sweep to the user.
    function testMerklClaimAndSweepToUser() public {
        if (!isValidBlock()) vm.skip(true);

        uint256 supplied = _supply(USER1, 1 ether);
        address fwd = _fwd(USER1);

        bytes32[] memory proof = _installTreeCrediting(fwd, REWARD_AMOUNT);
        _allowMerkl();

        // Triggered by an unrelated third party — claiming is permissionless.
        vm.prank(USER2);
        router.claimRewards(USER1, _merklClaimCalls(fwd, REWARD_AMOUNT, proof), _oneToken());

        assertEq(rewardToken.balanceOf(USER1), REWARD_AMOUNT, "rewards reached the user");
        assertEq(rewardToken.balanceOf(fwd), 0, "nothing stranded at the forwarder");
        assertEq(rewardToken.balanceOf(address(router)), 0, "nothing retained by the strategy");
        assertEq(rewardToken.balanceOf(USER2), 0, "the caller got nothing");

        // The real Distributor recorded the claim against the forwarder, not against the caller.
        (uint208 claimedAmount,,) = merkl.claimed(fwd, address(rewardToken));
        assertEq(uint256(claimedAmount), REWARD_AMOUNT, "Distributor credited the forwarder");

        // Not assertEq: installing the tree warps past the dispute period, so the real aWSTETH
        // balance has accrued a month of Aave interest by now. Non-decreasing is the invariant the
        // post-condition actually enforces, and a live venue only ever moves it up.
        assertGe(router.wstethOf(USER1), supplied, "the Aave position is untouched by the claim");
    }

    /// @notice Merkl amounts are cumulative: a second tree crediting more pays only the delta, and
    ///         our sweep moves exactly that delta.
    function testMerklSecondClaimPaysOnlyTheDelta() public {
        if (!isValidBlock()) vm.skip(true);

        _supply(USER1, 1 ether);
        address fwd = _fwd(USER1);

        bytes32[] memory proof = _installTreeCrediting(fwd, REWARD_AMOUNT);
        _allowMerkl();

        vm.prank(USER2);
        router.claimRewards(USER1, _merklClaimCalls(fwd, REWARD_AMOUNT, proof), _oneToken());
        assertEq(rewardToken.balanceOf(USER1), REWARD_AMOUNT);

        uint256 cumulative = REWARD_AMOUNT * 2;
        bytes32[] memory proof2 = _installTreeCrediting(fwd, cumulative);

        vm.prank(USER2);
        router.claimRewards(USER1, _merklClaimCalls(fwd, cumulative, proof2), _oneToken());

        assertEq(rewardToken.balanceOf(USER1), cumulative, "user holds the full cumulative amount");
    }

    /// @notice The allowlist is enforced against the live distributor too: until the timelock adds
    ///         the pair, the claim is refused.
    function testMerklClaimRefusedBeforeTimelockAllowsIt() public {
        if (!isValidBlock()) vm.skip(true);

        _supply(USER1, 1 ether);
        address fwd = _fwd(USER1);
        bytes32[] memory proof = _installTreeCrediting(fwd, REWARD_AMOUNT);

        assertFalse(router.isClaimTargetAllowed(MERKL_DISTRIBUTOR, MERKL_CLAIM_SELECTOR), "ships empty");

        vm.prank(USER2);
        vm.expectRevert(
            abi.encodeWithSelector(
                RewardClaimable.ClaimTargetNotAllowed.selector, MERKL_DISTRIBUTOR, MERKL_CLAIM_SELECTOR
            )
        );
        router.claimRewards(USER1, _merklClaimCalls(fwd, REWARD_AMOUNT, proof), _oneToken());

        assertEq(rewardToken.balanceOf(USER1), 0);
    }

    /// @notice A bad proof reverts inside the real Distributor and takes the whole claim with it —
    ///         we neither swallow it nor half-apply the sweep.
    function testMerklInvalidProofReverts() public {
        if (!isValidBlock()) vm.skip(true);

        _supply(USER1, 1 ether);
        address fwd = _fwd(USER1);
        _installTreeCrediting(fwd, REWARD_AMOUNT);
        _allowMerkl();

        bytes32[] memory badProof = new bytes32[](1);
        badProof[0] = keccak256("wrong sibling");

        vm.prank(USER2);
        vm.expectRevert();
        router.claimRewards(USER1, _merklClaimCalls(fwd, REWARD_AMOUNT, badProof), _oneToken());

        assertEq(rewardToken.balanceOf(USER1), 0, "nothing paid out on an invalid proof");
    }

    /// @notice Claiming for a user whose forwarder was never deployed reverts cleanly and creates
    ///         nothing, even though the address is CREATE2-predictable and appears in the tree.
    function testMerklClaimForUndeployedForwarderReverts() public {
        if (!isValidBlock()) vm.skip(true);

        address fwd = _fwd(USER2); // USER2 never supplied
        assertEq(fwd.code.length, 0, "precondition: no forwarder");

        bytes32[] memory proof = _installTreeCrediting(fwd, REWARD_AMOUNT);
        _allowMerkl();

        vm.prank(USER1);
        vm.expectRevert(abi.encodeWithSelector(RewardClaimable.ForwarderNotDeployed.selector, USER2));
        router.claimRewards(USER2, _merklClaimCalls(fwd, REWARD_AMOUNT, proof), _oneToken());

        assertEq(fwd.code.length, 0, "no forwarder deployed as a side effect");
    }
}
