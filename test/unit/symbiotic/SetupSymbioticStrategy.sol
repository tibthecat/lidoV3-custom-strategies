// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Test} from "forge-std/Test.sol";

import {StvStETHPool} from "src/StvStETHPool.sol";
import {StrategyCallForwarder} from "src/strategy/StrategyCallForwarder.sol";
import {SymbioticStrategy} from "src/strategy/SymbioticStrategy.sol";

import {ISymbioticVault} from "src/interfaces/symbiotic/ISymbioticVault.sol";

import {MockDashboard, MockDashboardFactory} from "test/mocks/MockDashboard.sol";
import {MockStETH} from "test/mocks/MockStETH.sol";
import {MockSymbioticVault} from "test/mocks/MockSymbioticVault.sol";
import {MockVaultHub} from "test/mocks/MockVaultHub.sol";
import {MockWithdrawalQueue} from "test/mocks/MockWithdrawalQueue.sol";
import {MockWstETH} from "test/mocks/MockWstETH.sol";

/**
 * @title SetupSymbioticStrategy
 * @notice Mock-backed harness for SymbioticStrategy unit tests, mirroring SetupAaveStrategy's shape.
 * @dev Wires the strategy against MockDashboard + MockSymbioticVault so the strategy's own logic —
 *      pause/allowlist gating, epoch-bounded exit bookkeeping, non-monotonic wstethOf, and the
 *      slashing shortfall path — is testable with no RPC. Extend this rather than re-wiring mocks per
 *      file.
 */
abstract contract SetupSymbioticStrategy is Test {
    StvStETHPool public pool;
    MockDashboard public dashboard;
    MockVaultHub public vaultHub;
    MockStETH public steth;
    MockWstETH public wsteth;
    MockWithdrawalQueue public withdrawalQueue;

    MockSymbioticVault public symbioticVault;

    SymbioticStrategy public strategyImpl;
    SymbioticStrategy public strategy;
    address public forwarderImpl;

    address public owner;
    address public alice;
    address public bob;

    uint256 public constant INITIAL_DEPOSIT = 1 ether;
    uint256 public constant RESERVE_RATIO_GAP_BP = 5_00; // 5%
    uint256 public constant EPOCH_DURATION = 7 days;

    bytes32 public constant STRATEGY_ID = keccak256("test.symbiotic.strategy");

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

        symbioticVault = new MockSymbioticVault(address(wsteth), EPOCH_DURATION);

        forwarderImpl = address(new StrategyCallForwarder());
        strategy = _deployStrategy(false);
    }

    /// @dev Deploys a fresh SymbioticStrategy behind a proxy and initializes it with `owner` as admin
    /// and supply pauser, then grants the resume/exit roles the tests drive. As with the other
    /// strategies, SUPPLY_FEATURE ends up *unpaused* on the proxy: the constructor's `_pauseFeature`
    /// writes to the implementation's storage, not the proxy's, and `initialize` does not pause it.
    function _deployStrategy(bool allowListEnabled) internal returns (SymbioticStrategy deployed) {
        strategyImpl = new SymbioticStrategy(
            STRATEGY_ID, forwarderImpl, address(pool), ISymbioticVault(address(symbioticVault)), allowListEnabled
        );

        deployed = SymbioticStrategy(payable(new ERC1967Proxy(address(strategyImpl), "")));
        deployed.initialize(owner, owner);

        vm.startPrank(owner);
        deployed.grantRole(deployed.SUPPLY_RESUME_ROLE(), owner);
        deployed.grantRole(deployed.WITHDRAW_PAUSE_ROLE(), owner);
        deployed.grantRole(deployed.WITHDRAW_RESUME_ROLE(), owner);
        vm.stopPrank();
    }

    /// @dev Amount of wstETH `user`'s forwarder may mint if it funds `ethToFund`.
    function _mintableFor(address user, uint256 ethToFund) internal view returns (uint256) {
        return pool.remainingMintingCapacitySharesOf(address(strategy.getStrategyCallForwarderAddress(user)), ethToFund);
    }

    function _forwarderOf(address user) internal view returns (address) {
        return address(strategy.getStrategyCallForwarderAddress(user));
    }

    /// @dev Advance the Symbiotic epoch clock by `n` whole epochs.
    function _advanceEpochs(uint256 n) internal {
        vm.warp(block.timestamp + n * EPOCH_DURATION);
    }
}
