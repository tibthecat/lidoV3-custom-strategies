// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Test} from "forge-std/Test.sol";

import {StvStETHPool} from "src/StvStETHPool.sol";
import {ISwapAdapter} from "src/interfaces/ISwapAdapter.sol";
import {IAavePool} from "src/interfaces/aave/IAavePool.sol";
import {MockAToken} from "src/mock/aave/MockAToken.sol";
import {MockAaveLeveragePool} from "src/mock/aave/MockAaveLeveragePool.sol";
import {MockSwapAdapter} from "src/mock/aave/MockSwapAdapter.sol";
import {MockVariableDebtToken} from "src/mock/aave/MockVariableDebtToken.sol";
import {AaveLeverageStrategy} from "src/strategy/AaveLeverageStrategy.sol";
import {StrategyCallForwarder} from "src/strategy/StrategyCallForwarder.sol";

import {MockDashboard, MockDashboardFactory} from "test/mocks/MockDashboard.sol";
import {MockStETH} from "test/mocks/MockStETH.sol";
import {MockVaultHub} from "test/mocks/MockVaultHub.sol";
import {MockWETH} from "test/mocks/MockWETH.sol";
import {MockWithdrawalQueue} from "test/mocks/MockWithdrawalQueue.sol";
import {MockWstETH} from "test/mocks/MockWstETH.sol";

/**
 * @title SetupAaveLeverageStrategy
 * @notice Mock-backed harness for AaveLeverageStrategy, which currently has no test coverage at
 *         all — neither unit nor integration.
 * @dev Wires the full Phase 3 surface: MockAaveLeveragePool (supply/withdraw/borrow/repay/
 *      flashLoanSimple/getUserAccountData), MockWETH, MockVariableDebtToken and MockSwapAdapter,
 *      all against the same MockDashboard-backed StvStETHPool the AaveStrategy unit tests use.
 *      Both the Aave pool and the swap adapter are seeded with WETH/wstETH liquidity so flash
 *      loans and unwind swaps can actually settle.
 */
abstract contract SetupAaveLeverageStrategy is Test {
    StvStETHPool public pool;
    MockDashboard public dashboard;
    MockVaultHub public vaultHub;
    MockStETH public steth;
    MockWstETH public wsteth;
    MockWithdrawalQueue public withdrawalQueue;

    MockWETH public weth;
    MockAaveLeveragePool public aavePool;
    MockAToken public aToken;
    MockVariableDebtToken public debtWeth;
    MockSwapAdapter public swapAdapter;

    AaveLeverageStrategy public strategyImpl;
    AaveLeverageStrategy public strategy;
    address public forwarderImpl;

    address public owner;
    address public alice;
    address public bob;
    address public liquidityProvider;

    /// @dev E-Mode category the strategies under test opt their forwarders into. Defaults to the
    /// mock's ETH-correlated category; set to 0 before calling _deployStrategy to build one with
    /// E-Mode disabled, which is how the leverage-ceiling difference gets exercised.
    uint8 public eModeCategoryId;

    uint256 public constant INITIAL_DEPOSIT = 1 ether;
    uint256 public constant RESERVE_RATIO_GAP_BP = 5_00; // 5%
    uint256 public constant MIN_HEALTH_FACTOR_WAD = 1.05e18;

    /// @dev Must match MockAaveLeveragePool.WSTETH_PRICE_IN_WETH_RAY so the swap adapter and the
    /// pool's notional oracle agree.
    uint256 public constant WSTETH_PRICE_IN_WETH_RAY = 1.15e27;

    uint256 public constant AAVE_WETH_LIQUIDITY = 500 ether;
    uint256 public constant ADAPTER_WETH_LIQUIDITY = 500 ether;

    bytes32 public constant STRATEGY_ID = keccak256("test.aave.leverage.strategy");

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
        aavePool = new MockAaveLeveragePool(address(wsteth), address(weth));
        aToken = aavePool.A_WSTETH();
        debtWeth = aavePool.DEBT_WETH();
        swapAdapter = new MockSwapAdapter(address(weth), address(wsteth), WSTETH_PRICE_IN_WETH_RAY);
        eModeCategoryId = aavePool.E_MODE_CATEGORY_ID();

        _seedLiquidity();

        forwarderImpl = address(new StrategyCallForwarder());
        strategy = _deployStrategy(false, MIN_HEALTH_FACTOR_WAD);
    }

    /// @dev The Aave mock needs WETH to lend and flash-lend; the swap adapter needs WETH to pay
    /// out unwind swaps. Both are funded from a dedicated LP account.
    function _seedLiquidity() internal {
        vm.startPrank(liquidityProvider);
        weth.deposit{value: AAVE_WETH_LIQUIDITY + ADAPTER_WETH_LIQUIDITY}();

        weth.approve(address(aavePool), AAVE_WETH_LIQUIDITY);
        aavePool.seedLiquidity(AAVE_WETH_LIQUIDITY);

        weth.approve(address(swapAdapter), ADAPTER_WETH_LIQUIDITY);
        swapAdapter.seedLiquidity(address(weth), ADAPTER_WETH_LIQUIDITY);
        vm.stopPrank();
    }

    function _deployStrategy(bool allowListEnabled, uint256 minHealthFactorWad)
        internal
        returns (AaveLeverageStrategy deployed)
    {
        strategyImpl = new AaveLeverageStrategy(_config(allowListEnabled, minHealthFactorWad));

        deployed = AaveLeverageStrategy(payable(new ERC1967Proxy(address(strategyImpl), "")));
        deployed.initialize(owner, owner);

        bytes32 resumeRole = deployed.SUPPLY_RESUME_ROLE();
        vm.prank(owner);
        deployed.grantRole(resumeRole, owner);
    }

    function _config(bool allowListEnabled, uint256 minHealthFactorWad)
        internal
        view
        returns (AaveLeverageStrategy.AaveLeverageConfig memory)
    {
        return AaveLeverageStrategy.AaveLeverageConfig({
            strategyId: STRATEGY_ID,
            strategyCallForwarderImpl: forwarderImpl,
            pool: address(pool),
            aavePool: IAavePool(address(aavePool)),
            aToken: address(aToken),
            weth: address(weth),
            debtWeth: address(debtWeth),
            swapAdapter: ISwapAdapter(address(swapAdapter)),
            allowListEnabled: allowListEnabled,
            minHealthFactorWad: minHealthFactorWad,
            eModeCategoryId: eModeCategoryId
        });
    }

    function _forwarderOf(address user) internal view returns (address) {
        return address(strategy.getStrategyCallForwarderAddress(user));
    }

    function _mintableFor(address user, uint256 ethToFund) internal view returns (uint256) {
        return pool.remainingMintingCapacitySharesOf(_forwarderOf(user), ethToFund);
    }

    /// @dev Opens a plain (unlevered) base position: deposit `ethAmount`, mint the full capacity
    /// it unlocks, and supply that as Aave collateral.
    function _openBasePosition(address user, uint256 ethAmount) internal returns (uint256 wstethSupplied) {
        wstethSupplied = _mintableFor(user, ethAmount);
        vm.prank(user);
        strategy.supply{value: ethAmount}(address(0), wstethSupplied, "");
    }
}
