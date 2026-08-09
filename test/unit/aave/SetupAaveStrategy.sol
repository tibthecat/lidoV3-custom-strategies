// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Test} from "forge-std/Test.sol";

import {StvStETHPool} from "src/StvStETHPool.sol";
import {MockAToken} from "src/mock/aave/MockAToken.sol";
import {MockAavePool} from "src/mock/aave/MockAavePool.sol";
import {AaveStrategy} from "src/strategy/AaveStrategy.sol";
import {StrategyCallForwarder} from "src/strategy/StrategyCallForwarder.sol";

import {MockDashboard, MockDashboardFactory} from "test/mocks/MockDashboard.sol";
import {MockStETH} from "test/mocks/MockStETH.sol";
import {MockVaultHub} from "test/mocks/MockVaultHub.sol";
import {MockWithdrawalQueue} from "test/mocks/MockWithdrawalQueue.sol";
import {MockWstETH} from "test/mocks/MockWstETH.sol";

/**
 * @title SetupAaveStrategy
 * @notice Mock-backed harness for AaveStrategy unit tests, mirroring SetupGGVStrategy's shape.
 * @dev The existing Aave coverage (test/integration/aave.test.sol and aave-mock.test.sol) needs a
 *      forked chain with a real Lido core. This harness wires the same strategy against
 *      MockDashboard + MockAavePool instead, so the strategy's own logic — pause gating, allowlist
 *      gating, exit-request bookkeeping, view derivation — is testable with no RPC.
 */
abstract contract SetupAaveStrategy is Test {
    StvStETHPool public pool;
    MockDashboard public dashboard;
    MockVaultHub public vaultHub;
    MockStETH public steth;
    MockWstETH public wsteth;
    MockWithdrawalQueue public withdrawalQueue;

    MockAavePool public aavePool;
    MockAToken public aToken;

    AaveStrategy public strategyImpl;
    AaveStrategy public strategy;
    address public forwarderImpl;

    address public owner;
    address public alice;
    address public bob;

    uint256 public constant INITIAL_DEPOSIT = 1 ether;
    uint256 public constant RESERVE_RATIO_GAP_BP = 5_00; // 5%

    bytes32 public constant STRATEGY_ID = keccak256("test.aave.strategy");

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
            address(dashboard),
            false,
            RESERVE_RATIO_GAP_BP,
            address(withdrawalQueue),
            address(0),
            keccak256("test.stv.steth.pool")
        );
        pool = StvStETHPool(payable(new ERC1967Proxy(address(poolImpl), "")));
        pool.initialize(owner, "Test", "stvETH");
        withdrawalQueue.setPool(address(pool));

        aavePool = new MockAavePool(address(wsteth));
        aToken = aavePool.A_TOKEN();

        forwarderImpl = address(new StrategyCallForwarder());
        strategy = _deployStrategy(false);
    }

    /// @dev Deploys a fresh AaveStrategy behind a proxy and initializes it with `owner` as admin
    /// and supply pauser. Note SUPPLY_FEATURE ends up *unpaused* on the proxy: the constructor's
    /// `_pauseFeature` writes to the implementation's storage, not the proxy's, and `initialize`
    /// does not pause it — same as the GGV/Mellow strategies.
    function _deployStrategy(bool allowListEnabled) internal returns (AaveStrategy deployed) {
        strategyImpl = new AaveStrategy(
            STRATEGY_ID, forwarderImpl, address(pool), address(aavePool), address(aToken), allowListEnabled
        );

        deployed = AaveStrategy(payable(new ERC1967Proxy(address(strategyImpl), "")));
        deployed.initialize(owner, owner);

        vm.startPrank(owner);
        deployed.grantRole(deployed.SUPPLY_RESUME_ROLE(), owner);
        vm.stopPrank();
    }

    /// @dev Amount of wstETH `user`'s forwarder may mint if it funds `ethToFund`.
    function _mintableFor(address user, uint256 ethToFund) internal view returns (uint256) {
        return pool.remainingMintingCapacitySharesOf(address(strategy.getStrategyCallForwarderAddress(user)), ethToFund);
    }

    function _forwarderOf(address user) internal view returns (address) {
        return address(strategy.getStrategyCallForwarderAddress(user));
    }
}
