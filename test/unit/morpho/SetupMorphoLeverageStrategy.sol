// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Test} from "forge-std/Test.sol";

import {StvStETHPool} from "src/StvStETHPool.sol";
import {ISwapAdapter} from "src/interfaces/ISwapAdapter.sol";
import {MockSwapAdapter} from "src/mock/aave/MockSwapAdapter.sol";
import {MorphoLeverageStrategy} from "src/strategy/MorphoLeverageStrategy.sol";
import {StrategyCallForwarder} from "src/strategy/StrategyCallForwarder.sol";

import {MockDashboard, MockDashboardFactory} from "test/mocks/MockDashboard.sol";
import {MockMorpho} from "test/mocks/MockMorpho.sol";
import {MockMorphoOracle} from "test/mocks/MockMorphoOracle.sol";
import {MockStETH} from "test/mocks/MockStETH.sol";
import {MockVaultHub} from "test/mocks/MockVaultHub.sol";
import {MockWETH} from "test/mocks/MockWETH.sol";
import {MockWithdrawalQueue} from "test/mocks/MockWithdrawalQueue.sol";
import {MockWstETH} from "test/mocks/MockWstETH.sol";

/**
 * @title SetupMorphoLeverageStrategy
 * @notice Mock-backed harness for MorphoLeverageStrategy, mirroring SetupAaveLeverageStrategy but
 *         against MockMorpho + a settable MockMorphoOracle. Milestone 1 exercises the supply-only
 *         surface; the same wiring (WETH liquidity in the Morpho mock, a seeded swap adapter, the
 *         oracle) is already in place for the leverage milestone.
 * @dev The main `strategy` is deployed, granted the resume role, and RESUMED in setUp so supply/exit
 *      tests can run. Tests that need a paused strategy (constructor/pause coverage) deploy a fresh
 *      one via _deployStrategy and leave it paused.
 */
abstract contract SetupMorphoLeverageStrategy is Test {
    StvStETHPool public pool;
    MockDashboard public dashboard;
    MockVaultHub public vaultHub;
    MockStETH public steth;
    MockWstETH public wsteth;
    MockWithdrawalQueue public withdrawalQueue;

    MockWETH public weth;
    MockMorpho public morpho;
    MockMorphoOracle public oracle;
    MockSwapAdapter public swapAdapter;

    MorphoLeverageStrategy public strategyImpl;
    MorphoLeverageStrategy public strategy;
    address public forwarderImpl;

    address public owner;
    address public alice;
    address public bob;
    address public liquidityProvider;

    uint256 public constant INITIAL_DEPOSIT = 1 ether;
    uint256 public constant RESERVE_RATIO_GAP_BP = 5_00; // 5%
    uint256 public constant MIN_HEALTH_FACTOR_WAD = 1.05e18;

    /// @dev 1 wstETH = 1.15 WETH. The swap adapter wants this in ray (1e27); the Morpho oracle wants
    /// it in ORACLE_PRICE_SCALE (1e36). Keep both in sync so a swap and a health check agree.
    uint256 public constant WSTETH_PRICE_IN_WETH_RAY = 1.15e27;
    uint256 public constant WSTETH_PRICE_IN_WETH_ORACLE = 1.15e36;

    uint256 public constant MARKET_LLTV = 0.86e18;
    address public constant MARKET_IRM = address(0x159A); // unused by the mock; just non-zero

    uint256 public constant MORPHO_WETH_LIQUIDITY = 500 ether;
    uint256 public constant ADAPTER_WETH_LIQUIDITY = 500 ether;

    bytes32 public constant STRATEGY_ID = keccak256("test.morpho.leverage.strategy");

    function setUp() public virtual {
        owner = makeAddr("owner");
        alice = makeAddr("alice");
        bob = makeAddr("bob");
        liquidityProvider = makeAddr("liquidityProvider");

        vm.deal(owner, 100 ether);
        vm.deal(alice, 1000 ether);
        vm.deal(bob, 1000 ether);
        vm.deal(liquidityProvider, 10_000 ether);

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

        weth = new MockWETH();
        morpho = new MockMorpho();
        oracle = new MockMorphoOracle(WSTETH_PRICE_IN_WETH_ORACLE);
        swapAdapter = new MockSwapAdapter(address(weth), address(wsteth), WSTETH_PRICE_IN_WETH_RAY);

        _seedLiquidity();

        forwarderImpl = address(new StrategyCallForwarder());
        strategy = _deployStrategy(false, MIN_HEALTH_FACTOR_WAD);

        // initialize() pauses SUPPLY_FEATURE on the proxy; resume so supply/exit tests can run.
        vm.prank(owner);
        strategy.resumeSupply();
    }

    /// @dev The Morpho mock needs WETH to lend/flash-lend; the swap adapter needs WETH to pay out
    /// unwind swaps. Both funded from a dedicated LP account.
    function _seedLiquidity() internal {
        vm.startPrank(liquidityProvider);
        weth.deposit{value: MORPHO_WETH_LIQUIDITY + ADAPTER_WETH_LIQUIDITY}();

        weth.transfer(address(morpho), MORPHO_WETH_LIQUIDITY);

        weth.approve(address(swapAdapter), ADAPTER_WETH_LIQUIDITY);
        swapAdapter.seedLiquidity(address(weth), ADAPTER_WETH_LIQUIDITY);
        vm.stopPrank();
    }

    /// @dev Deploys a fresh strategy behind a proxy, initializes it (owner = admin + pauser), and
    /// grants owner the resume role. The returned strategy is left PAUSED (initialize pauses it);
    /// resume it explicitly if the test needs to supply.
    function _deployStrategy(bool allowListEnabled, uint256 minHealthFactorWad)
        internal
        returns (MorphoLeverageStrategy deployed)
    {
        strategyImpl = new MorphoLeverageStrategy(_config(allowListEnabled, minHealthFactorWad));

        deployed = MorphoLeverageStrategy(payable(new ERC1967Proxy(address(strategyImpl), "")));
        deployed.initialize(owner, owner);

        bytes32 resumeRole = deployed.SUPPLY_RESUME_ROLE();
        vm.prank(owner);
        deployed.grantRole(resumeRole, owner);
    }

    function _config(bool allowListEnabled, uint256 minHealthFactorWad)
        internal
        view
        returns (MorphoLeverageStrategy.MorphoLeverageConfig memory)
    {
        return MorphoLeverageStrategy.MorphoLeverageConfig({
            strategyId: STRATEGY_ID,
            strategyCallForwarderImpl: forwarderImpl,
            pool: address(pool),
            morpho: address(morpho),
            weth: address(weth),
            swapAdapter: ISwapAdapter(address(swapAdapter)),
            minHealthFactorWad: minHealthFactorWad,
            marketLoanToken: address(weth),
            marketCollateralToken: address(wsteth),
            marketOracle: address(oracle),
            marketIrm: MARKET_IRM,
            marketLltv: MARKET_LLTV,
            allowListEnabled: allowListEnabled
        });
    }

    function _forwarderOf(address user) internal view returns (address) {
        return address(strategy.getStrategyCallForwarderAddress(user));
    }

    function _mintableFor(address user, uint256 ethToFund) internal view returns (uint256) {
        return pool.remainingMintingCapacitySharesOf(_forwarderOf(user), ethToFund);
    }

    /// @dev Opens a plain (unlevered) base position: deposit `ethAmount`, mint the full capacity it
    /// unlocks, and supply that as Morpho collateral.
    function _openBasePosition(address user, uint256 ethAmount) internal returns (uint256 wstethSupplied) {
        wstethSupplied = _mintableFor(user, ethAmount);
        vm.prank(user);
        strategy.supply{value: ethAmount}(address(0), wstethSupplied, "");
    }
}
