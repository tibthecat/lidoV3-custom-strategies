// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Test} from "forge-std/Test.sol";

import {StvStETHPool} from "src/StvStETHPool.sol";
import {ISymbioticVault} from "src/interfaces/symbiotic/ISymbioticVault.sol";
import {MockAToken} from "src/mock/aave/MockAToken.sol";
import {MockAavePool} from "src/mock/aave/MockAavePool.sol";
import {AaveStrategy} from "src/strategy/AaveStrategy.sol";
import {CompositeStrategy} from "src/strategy/CompositeStrategy.sol";
import {StrategyCallForwarder} from "src/strategy/StrategyCallForwarder.sol";
import {SymbioticStrategy} from "src/strategy/SymbioticStrategy.sol";

import {MockDashboard, MockDashboardFactory} from "test/mocks/MockDashboard.sol";
import {MockStETH} from "test/mocks/MockStETH.sol";
import {MockSymbioticVault} from "test/mocks/MockSymbioticVault.sol";
import {MockVaultHub} from "test/mocks/MockVaultHub.sol";
import {MockWithdrawalQueue} from "test/mocks/MockWithdrawalQueue.sol";
import {MockWstETH} from "test/mocks/MockWstETH.sol";

/// @dev Minimal admin surface shared by both children, used to resume them regardless of concrete type.
interface IChildAdmin {
    function SUPPLY_RESUME_ROLE() external view returns (bytes32);
    function resumeSupply() external;
    function grantRole(bytes32 role, address account) external;
    function isFeaturePaused(bytes32 featureId) external view returns (bool);
    function SUPPLY_FEATURE() external view returns (bytes32);
}

/**
 * @title SetupCompositeAsync
 * @notice Milestone 2 harness: composes a SYNCHRONOUS child (AaveStrategy) with an EPOCH-bounded async
 *         child (SymbioticStrategy) behind CompositeStrategy, against MockDashboard + MockAavePool +
 *         MockSymbioticVault. This is the pairing that exercises the partial-settlement state machine:
 *         the Aave leg of an exit settles immediately, while the Symbiotic leg is claimable only after
 *         its vault epoch elapses.
 * @dev Pool allowlist ENABLED (only the composite is allowlisted); children ship with their own
 *      allowlist disabled (constraint 7). Resume is idempotent — both children ship unpaused (their
 *      constructor pause never reaches the proxy), so the composite is the only thing that needs
 *      resuming here.
 */
abstract contract SetupCompositeAsync is Test {
    StvStETHPool public pool;
    MockDashboard public dashboard;
    MockVaultHub public vaultHub;
    MockStETH public steth;
    MockWstETH public wsteth;
    MockWithdrawalQueue public withdrawalQueue;

    // child 0 (Aave, sync)
    MockAavePool public aavePool;
    MockAToken public aToken;

    // child 1 (Symbiotic, epoch)
    MockSymbioticVault public symbioticVault;

    CompositeStrategy public composite;
    address public forwarderImpl;

    address public owner;
    address public alice;
    address public bob;

    uint256 public constant INITIAL_DEPOSIT = 1 ether;
    uint256 public constant RESERVE_RATIO_GAP_BP = 5_00; // 5%
    uint256 public constant EPOCH_DURATION = 7 days;

    bytes32 public constant AAVE_STRATEGY_ID = keccak256("test.composite.async.aave.child");
    bytes32 public constant SYMBIOTIC_STRATEGY_ID = keccak256("test.composite.async.symbiotic.child");
    bytes32 public constant COMPOSITE_STRATEGY_ID = keccak256("test.composite.async.strategy");

    function setUp() public virtual {
        owner = makeAddr("owner");
        alice = makeAddr("alice");
        bob = makeAddr("bob");

        vm.deal(owner, 100 ether);
        vm.deal(alice, 1000 ether);
        vm.deal(bob, 1000 ether);

        dashboard = new MockDashboardFactory().createMockDashboard(owner);
        steth = dashboard.STETH();
        wsteth = dashboard.WSTETH();
        vaultHub = dashboard.VAULT_HUB();

        dashboard.fund{value: INITIAL_DEPOSIT}();

        withdrawalQueue = new MockWithdrawalQueue();

        StvStETHPool poolImpl = new StvStETHPool(
            address(dashboard), true, RESERVE_RATIO_GAP_BP, address(withdrawalQueue), address(0), keccak256("test.pool")
        );
        pool = StvStETHPool(payable(new ERC1967Proxy(address(poolImpl), "")));
        pool.initialize(owner, "Test", "stvETH");
        withdrawalQueue.setPool(address(pool));

        aavePool = new MockAavePool(address(wsteth));
        aToken = aavePool.A_TOKEN();
        symbioticVault = new MockSymbioticVault(address(wsteth), EPOCH_DURATION);

        forwarderImpl = address(new StrategyCallForwarder());

        composite = _deployComposite(5_000, 5_000);
        _resumeAll(composite);

        vm.prank(owner);
        pool.addToAllowList(address(composite));
    }

    /// @dev child 0 = AaveStrategy (sync), child 1 = SymbioticStrategy (epoch).
    function _deployComposite(uint16 w0, uint16 w1) internal returns (CompositeStrategy deployed) {
        address aaveImpl = address(
            new AaveStrategy(AAVE_STRATEGY_ID, forwarderImpl, address(pool), address(aavePool), address(aToken), false)
        );
        address symbioticImpl = address(
            new SymbioticStrategy(
                SYMBIOTIC_STRATEGY_ID, forwarderImpl, address(pool), ISymbioticVault(address(symbioticVault)), false
            )
        );

        address[] memory childImpls = new address[](2);
        childImpls[0] = aaveImpl;
        childImpls[1] = symbioticImpl;
        uint16[] memory weights = new uint16[](2);
        weights[0] = w0;
        weights[1] = w1;

        CompositeStrategy impl =
            new CompositeStrategy(COMPOSITE_STRATEGY_ID, forwarderImpl, address(pool), childImpls, weights, false);
        deployed = CompositeStrategy(payable(new ERC1967Proxy(address(impl), "")));
        deployed.initialize(owner, owner);
    }

    function _resumeAll(CompositeStrategy c) internal {
        vm.startPrank(owner);
        c.grantRole(c.SUPPLY_RESUME_ROLE(), owner);
        c.grantRole(c.ALLOCATION_MANAGER_ROLE(), owner);
        c.resumeSupply();
        vm.stopPrank();

        uint256 n = c.childCount();
        for (uint256 i = 0; i < n; ++i) {
            (address childStrategy,,) = c.childAt(i);
            IChildAdmin child = IChildAdmin(childStrategy);
            vm.startPrank(owner);
            child.grantRole(child.SUPPLY_RESUME_ROLE(), owner);
            if (child.isFeaturePaused(child.SUPPLY_FEATURE())) {
                child.resumeSupply();
            }
            vm.stopPrank();
        }
    }

    // ================================================================================
    // HELPERS
    // ================================================================================

    function _forwarderC(address user) internal view returns (address) {
        return address(composite.getStrategyCallForwarderAddress(user));
    }

    function _supply(address user, uint256 ethToFund, uint256 wstethToMint) internal returns (uint256 stv) {
        bytes[] memory perChild = new bytes[](2);
        vm.prank(user);
        stv = composite.supply{value: ethToFund}(address(0), wstethToMint, abi.encode(perChild));
    }

    /// @dev Advance the Symbiotic epoch clock by `n` whole epochs.
    function _advanceEpochs(uint256 n) internal {
        vm.warp(block.timestamp + n * EPOCH_DURATION);
    }
}
