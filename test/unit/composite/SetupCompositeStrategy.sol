// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Test} from "forge-std/Test.sol";

import {StvStETHPool} from "src/StvStETHPool.sol";
import {MockAToken} from "src/mock/aave/MockAToken.sol";
import {MockAavePool} from "src/mock/aave/MockAavePool.sol";
import {AaveStrategy} from "src/strategy/AaveStrategy.sol";
import {CompositeStrategy} from "src/strategy/CompositeStrategy.sol";
import {LendingRouterStrategy} from "src/strategy/LendingRouterStrategy.sol";
import {StrategyCallForwarder} from "src/strategy/StrategyCallForwarder.sol";
import {AaveVenueAdapter} from "src/strategy/adapters/AaveVenueAdapter.sol";

import {MockDashboard, MockDashboardFactory} from "test/mocks/MockDashboard.sol";
import {MockStETH} from "test/mocks/MockStETH.sol";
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
 * @title SetupCompositeStrategy
 * @notice Mock-backed harness for CompositeStrategy (Milestone 1) unit tests. Composes two live,
 *         synchronous children against a single MockDashboard-backed pool:
 *           - child 0: AaveStrategy (MockAavePool)
 *           - child 1: LendingRouterStrategy with a single Aave venue (AaveVenueAdapter over a second
 *             MockAavePool)
 * @dev Both children are deployed with their OWN allowlist disabled (constraint 7): under composition
 *      the composite is the single allowlist gate and forwarder_C is never on a child allowlist. Only
 *      the composite proxy is allowlisted on the pool (Factory does this in prod).
 */
abstract contract SetupCompositeStrategy is Test {
    StvStETHPool public pool;
    MockDashboard public dashboard;
    MockVaultHub public vaultHub;
    MockStETH public steth;
    MockWstETH public wsteth;
    MockWithdrawalQueue public withdrawalQueue;

    // child 0 (Aave)
    MockAavePool public aavePoolA;
    MockAToken public aTokenA;

    // child 1 (LendingRouter -> Aave venue)
    MockAavePool public aavePoolB;
    MockAToken public aTokenB;
    AaveVenueAdapter public aaveAdapterB;

    CompositeStrategy public composite;
    address public forwarderImpl;

    address public owner;
    address public alice;
    address public bob;

    uint256 public constant INITIAL_DEPOSIT = 1 ether;
    uint256 public constant RESERVE_RATIO_GAP_BP = 5_00; // 5%

    bytes32 public constant AAVE_STRATEGY_ID = keccak256("test.composite.aave.child");
    bytes32 public constant LENDING_STRATEGY_ID = keccak256("test.composite.lending.child");
    bytes32 public constant COMPOSITE_STRATEGY_ID = keccak256("test.composite.strategy");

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

        // Pool allowlist ENABLED so the tests genuinely exercise constraint 7: only the composite is
        // allowlisted, children are not, and supply still works because the composite performs the
        // depositETH leg itself.
        StvStETHPool poolImpl = new StvStETHPool(
            address(dashboard),
            true,
            RESERVE_RATIO_GAP_BP,
            address(withdrawalQueue),
            address(0),
            keccak256("test.stv.steth.pool")
        );
        pool = StvStETHPool(payable(new ERC1967Proxy(address(poolImpl), "")));
        pool.initialize(owner, "Test", "stvETH");
        withdrawalQueue.setPool(address(pool));

        aavePoolA = new MockAavePool(address(wsteth));
        aTokenA = aavePoolA.A_TOKEN();

        aavePoolB = new MockAavePool(address(wsteth));
        aTokenB = aavePoolB.A_TOKEN();
        aaveAdapterB = new AaveVenueAdapter(address(wsteth), address(aavePoolB), address(aTokenB));

        forwarderImpl = address(new StrategyCallForwarder());

        composite = _deployComposite(false, 5_000, 5_000);
        _resumeAll(composite);

        vm.prank(owner);
        pool.addToAllowList(address(composite));
    }

    /// @dev Builds child implementations and a composite proxy with the given weights. The composite
    ///      is initialized (children deployed + ship paused) but not yet resumed/allowlisted.
    function _deployComposite(bool allowListEnabled, uint16 w0, uint16 w1)
        internal
        returns (CompositeStrategy deployed)
    {
        address aaveImpl = address(
            new AaveStrategy(
                AAVE_STRATEGY_ID, forwarderImpl, address(pool), address(aavePoolA), address(aTokenA), false
            )
        );

        address[] memory adapters = new address[](1);
        adapters[0] = address(aaveAdapterB);
        address lendingImpl =
            address(new LendingRouterStrategy(LENDING_STRATEGY_ID, forwarderImpl, address(pool), adapters, 0, false));

        address[] memory childImpls = new address[](2);
        childImpls[0] = aaveImpl;
        childImpls[1] = lendingImpl;
        uint16[] memory weights = new uint16[](2);
        weights[0] = w0;
        weights[1] = w1;

        CompositeStrategy impl = new CompositeStrategy(
            COMPOSITE_STRATEGY_ID, forwarderImpl, address(pool), childImpls, weights, allowListEnabled
        );
        deployed = CompositeStrategy(payable(new ERC1967Proxy(address(impl), "")));
        deployed.initialize(owner, owner);
    }

    /// @dev Grants owner all admin roles on the composite and every child, then resumes supply
    ///      everywhere. Mirrors the multi-step unpause the deploy script performs in prod.
    function _resumeAll(CompositeStrategy c) internal {
        vm.startPrank(owner);
        c.grantRole(c.SUPPLY_RESUME_ROLE(), owner);
        c.grantRole(c.ALLOCATION_MANAGER_ROLE(), owner);
        c.resumeSupply();
        vm.stopPrank();

        // Resume is idempotent: children ship paused inconsistently — LendingRouterStrategy re-pauses
        // in initialize(), AaveStrategy does not (its constructor _pauseFeature never reaches the
        // proxy). A real deploy script faces the same and must resume only what is actually paused.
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

    /// @dev The composite's per-user forwarder (forwarder_C).
    function _forwarderC(address user) internal view returns (address) {
        return address(composite.getStrategyCallForwarderAddress(user));
    }

    /// @dev Total mintable wstETH if `user` supplies `ethToFund` split by current enabled weights.
    function _compositeMintable(address user, uint256 ethToFund) internal view returns (uint256 sum) {
        uint256 n = composite.childCount();
        for (uint256 i = 0; i < n; ++i) {
            (,, bool enabled) = composite.childAt(i);
            if (!enabled) continue;
            (, uint16 weightBps,) = composite.childAt(i);
            uint256 ethSlice = (ethToFund * weightBps) / 10_000;
            address fwdA = composite.childForwarderOf(i, user);
            sum += pool.remainingMintingCapacitySharesOf(fwdA, ethSlice);
        }
    }

    /// @dev Supplies `ethToFund` ETH minting `wstethToMint`, passing empty params to each enabled child.
    function _supply(address user, uint256 ethToFund, uint256 wstethToMint) internal returns (uint256 stv) {
        bytes[] memory perChild = _emptyPerChild();
        vm.prank(user);
        stv = composite.supply{value: ethToFund}(address(0), wstethToMint, abi.encode(perChild));
    }

    /// @dev One empty blob per currently-enabled child.
    function _emptyPerChild() internal view returns (bytes[] memory perChild) {
        uint256 n = composite.childCount();
        uint256 enabled;
        for (uint256 i = 0; i < n; ++i) {
            (,, bool e) = composite.childAt(i);
            if (e) ++enabled;
        }
        perChild = new bytes[](enabled);
        for (uint256 i = 0; i < enabled; ++i) {
            perChild[i] = bytes("");
        }
    }

    /// @dev Simulates interest accrual on child 0's Aave position: mints extra aWSTETH to the holder
    ///      AND backs it with underlying wstETH in the pool (real Aave interest is liquidity-backed,
    ///      so a later withdrawal of the accrued amount must have liquidity to settle against).
    function _accrueChild0(address holder, uint256 extra) internal {
        vm.prank(address(aavePoolA));
        aTokenA.mint(holder, extra);
        deal(address(wsteth), address(aavePoolA), wsteth.balanceOf(address(aavePoolA)) + extra);
    }

    /// @dev Simulates interest accrual on child 1's Aave venue position (see {_accrueChild0}).
    function _accrueChild1(address holder, uint256 extra) internal {
        vm.prank(address(aavePoolB));
        aTokenB.mint(holder, extra);
        deal(address(wsteth), address(aavePoolB), wsteth.balanceOf(address(aavePoolB)) + extra);
    }
}
