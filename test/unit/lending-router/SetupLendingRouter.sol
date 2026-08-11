// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Test} from "forge-std/Test.sol";

import {StvStETHPool} from "src/StvStETHPool.sol";
import {MockAToken} from "src/mock/aave/MockAToken.sol";
import {MockAavePool} from "src/mock/aave/MockAavePool.sol";
import {AaveVenueAdapter} from "src/strategy/adapters/AaveVenueAdapter.sol";
import {MorphoVenueAdapter} from "src/strategy/adapters/MorphoVenueAdapter.sol";
import {LendingRouterStrategy} from "src/strategy/LendingRouterStrategy.sol";
import {StrategyCallForwarder} from "src/strategy/StrategyCallForwarder.sol";
import {MarketParams} from "src/interfaces/morpho/IMorpho.sol";

import {MockDashboard, MockDashboardFactory} from "test/mocks/MockDashboard.sol";
import {MockStETH} from "test/mocks/MockStETH.sol";
import {MockVaultHub} from "test/mocks/MockVaultHub.sol";
import {MockWithdrawalQueue} from "test/mocks/MockWithdrawalQueue.sol";
import {MockWstETH} from "test/mocks/MockWstETH.sol";
import {MockMorpho} from "test/mocks/MockMorpho.sol";
import {MockMorphoOracle} from "test/mocks/MockMorphoOracle.sol";

/**
 * @title SetupLendingRouter
 * @notice Mock-backed harness for LendingRouterStrategy unit tests. Wires the router against a
 *         MockDashboard-backed pool and two venues:
 *           - venue 0 (VENUE_AAVE): MockAavePool + AaveVenueAdapter
 *           - venue 1 (VENUE_MORPHO): MockMorpho (wstETH as loan token) + MorphoVenueAdapter
 * @dev Unlike SetupAaveStrategy, the router genuinely ships PAUSED (it re-pauses SUPPLY_FEATURE in
 *      initialize), so `_deployStrategy` resumes supply after granting roles. `_deployStrategyRaw`
 *      returns a fresh, still-paused instance for the ships-paused assertion.
 */
abstract contract SetupLendingRouter is Test {
    StvStETHPool public pool;
    MockDashboard public dashboard;
    MockVaultHub public vaultHub;
    MockStETH public steth;
    MockWstETH public wsteth;
    MockWithdrawalQueue public withdrawalQueue;

    MockAavePool public aavePool;
    MockAToken public aToken;
    AaveVenueAdapter public aaveAdapter;

    MockMorpho public morpho;
    MockMorphoOracle public morphoOracle;
    MorphoVenueAdapter public morphoAdapter;
    MarketParams public morphoMarket;

    LendingRouterStrategy public strategyImpl;
    LendingRouterStrategy public strategy;
    address public forwarderImpl;

    address public owner;
    address public alice;
    address public bob;
    address public keeper;

    uint16 public constant VENUE_AAVE = 0;
    uint16 public constant VENUE_MORPHO = 1;

    uint256 public constant INITIAL_DEPOSIT = 1 ether;
    uint256 public constant RESERVE_RATIO_GAP_BP = 5_00; // 5%

    bytes32 public constant STRATEGY_ID = keccak256("test.lending-router.strategy");

    function setUp() public virtual {
        owner = makeAddr("owner");
        alice = makeAddr("alice");
        bob = makeAddr("bob");
        keeper = makeAddr("keeper");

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

        // Venue 0: Aave.
        aavePool = new MockAavePool(address(wsteth));
        aToken = aavePool.A_TOKEN();
        aaveAdapter = new AaveVenueAdapter(address(wsteth), address(aavePool), address(aToken));

        // Venue 1: Morpho, supplying wstETH as the loan token.
        morpho = new MockMorpho();
        morphoOracle = new MockMorphoOracle(1e36);
        morphoMarket = MarketParams({
            loanToken: address(wsteth),
            collateralToken: address(steth),
            oracle: address(morphoOracle),
            irm: address(0),
            lltv: 0
        });
        morphoAdapter = new MorphoVenueAdapter(address(wsteth), address(morpho), morphoMarket);

        forwarderImpl = address(new StrategyCallForwarder());
        strategy = _deployStrategy(false);
    }

    /// @dev Deploys, initializes (venues seeded, ships paused), grants owner all admin roles, and
    ///      resumes supply. Also grants the pool allowlist entry so the forwarders can deposit.
    function _deployStrategy(bool allowListEnabled) internal returns (LendingRouterStrategy deployed) {
        deployed = _deployStrategyRaw(allowListEnabled);

        vm.startPrank(owner);
        deployed.grantRole(deployed.SUPPLY_RESUME_ROLE(), owner);
        deployed.grantRole(deployed.VENUE_MANAGER_ROLE(), owner);
        deployed.grantRole(deployed.REBALANCE_ROLE(), keeper);
        deployed.resumeSupply();
        vm.stopPrank();

        // Strategy proxy must be allowlisted on the pool to deposit (Factory does this in prod).
        vm.prank(owner);
        pool.addToAllowList(address(deployed));
    }

    /// @dev Fresh instance: initialized but still paused, no extra roles/allowlist. For the
    ///      ships-paused assertion and constructor tests.
    function _deployStrategyRaw(bool allowListEnabled) internal returns (LendingRouterStrategy deployed) {
        address[] memory adapters = new address[](2);
        adapters[0] = address(aaveAdapter);
        adapters[1] = address(morphoAdapter);

        strategyImpl = new LendingRouterStrategy(
            STRATEGY_ID, forwarderImpl, address(pool), adapters, VENUE_AAVE, allowListEnabled
        );
        deployed = LendingRouterStrategy(payable(new ERC1967Proxy(address(strategyImpl), "")));
        deployed.initialize(owner, owner);
    }

    /// @dev Amount of wstETH `user`'s forwarder may mint if it funds `ethToFund`.
    function _mintableFor(address user, uint256 ethToFund) internal view returns (uint256) {
        return pool.remainingMintingCapacitySharesOf(address(strategy.getStrategyCallForwarderAddress(user)), ethToFund);
    }

    function _forwarderOf(address user) internal view returns (address) {
        return address(strategy.getStrategyCallForwarderAddress(user));
    }

    /// @dev Supplies `ethToFund` ETH into `venueId`, minting the full mintable amount. Returns the
    ///      wstETH minted (== venue balance for the 1:1 mocks).
    function _supplyToVenue(address user, uint256 ethToFund, uint16 venueId) internal returns (uint256 minted) {
        minted = _mintableFor(user, ethToFund);
        vm.prank(user);
        strategy.supply{value: ethToFund}(address(0), minted, abi.encode(venueId));
    }

    /// @dev Simulates Aave interest accrual by minting extra aWSTETH to `holder`.
    function _accrueAave(address holder, uint256 extra) internal {
        vm.prank(address(aavePool));
        aToken.mint(holder, extra);
    }
}
