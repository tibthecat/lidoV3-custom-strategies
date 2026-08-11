// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {StvStrategyPoolHarness} from "test/utils/StvStrategyPoolHarness.sol";

import {StvStETHPool} from "../../src/StvStETHPool.sol";
import {LendingRouterStrategyFactory} from "../../src/factories/LendingRouterStrategyFactory.sol";
import {IStrategy} from "../../src/interfaces/IStrategy.sol";
import {MarketParams} from "../../src/interfaces/morpho/IMorpho.sol";
import {LendingRouterStrategy} from "../../src/strategy/LendingRouterStrategy.sol";
import {AaveVenueAdapter} from "../../src/strategy/adapters/AaveVenueAdapter.sol";
import {MorphoVenueAdapter} from "../../src/strategy/adapters/MorphoVenueAdapter.sol";

import {MockMorpho} from "test/mocks/MockMorpho.sol";
import {MockMorphoOracle} from "test/mocks/MockMorphoOracle.sol";

/**
 * @title LendingRouterIntegrationTest
 * @notice Mainnet-fork integration test for LendingRouterStrategy, mirroring AaveIntegrationTest's
 *         shape (real Lido core via _initializeCore(), StvStrategyPoolHarness). Venue 0 is the **real
 *         Aave v3 wstETH reserve**; venue 1 is a MockMorpho fixture supplying wstETH as the loan
 *         token.
 * @dev The second venue is mocked deliberately: a liquid Morpho Blue market with wstETH as the *loan*
 *      token is not assumed to exist at any given fork block, so pinning the test to one would make it
 *      brittle. Venue 0 exercises a real lending venue end-to-end; venue 1 exercises the router's
 *      multi-venue accounting, rebalance and cross-venue exit paths. Swap the MockMorpho for a real
 *      market (and drop this note) once a target wstETH-loan market is chosen.
 *
 *      Unlike AaveStrategy — whose constructor-time pause never reached its proxy — this strategy
 *      genuinely ships paused (it re-pauses in initialize), so setUp resumes supply via the timelock.
 *
 *      Run: just test-integration lending-router.test.sol   (needs a mainnet fork).
 */
contract LendingRouterIntegrationTest is StvStrategyPoolHarness {
    address public constant WSTETH = 0x7f39C581F595B53c5cb19bD0b3f8dA6c935E2Ca0;
    address public constant AAVE_POOL = 0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2;
    address public constant A_WSTETH = 0x0B925eD163218f6662a35e0f0371Ac234f9E9371;

    uint16 internal constant VENUE_AAVE = 0;
    uint16 internal constant VENUE_MORPHO = 1;

    LendingRouterStrategy public router;
    StvStETHPool public pool;
    MockMorpho public morpho;
    MockMorphoOracle public morphoOracle;

    WrapperContext public ctx;
    address public keeper;

    function isValidBlock() internal view returns (bool) {
        return block.chainid == 1 && block.number >= 24684689;
    }

    /// @dev Overrides the harness seam to wire LENDING_ROUTER: deploys venue 0 (real Aave) and venue
    ///      1 (the MockMorpho fixture from setUp) adapters and the router factory. Kept out of the
    ///      base harness so its per-branch locals never enter the shared _deployWrapperSystem frame
    ///      (which would hit stack-too-deep under via_ir). `deployParams` is unused for this kind.
    function _selectStrategyFactory(StrategyKind strategyKind, bytes memory deployParams)
        internal
        override
        returns (address strategyFactoryAddress, bytes memory strategyDeployBytes)
    {
        if (strategyKind != StrategyKind.LENDING_ROUTER) {
            return super._selectStrategyFactory(strategyKind, deployParams);
        }

        address[] memory adapters = new address[](2);
        adapters[0] = address(new AaveVenueAdapter(address(wsteth), AAVE_POOL, A_WSTETH));
        adapters[1] = address(
            new MorphoVenueAdapter(
                address(wsteth),
                address(morpho),
                MarketParams({
                    loanToken: address(wsteth),
                    collateralToken: address(steth),
                    oracle: address(morphoOracle),
                    irm: address(0),
                    lltv: 0
                })
            )
        );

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

        keeper = makeAddr("keeper");

        // Deployed before the pool so the _selectStrategyFactory override can wire venue 1 to them.
        morpho = new MockMorpho();
        morphoOracle = new MockMorphoOracle(1e36);

        ctx = _deployStvStETHPool(true, 0, 0, StrategyKind.LENDING_ROUTER, "");
        pool = StvStETHPool(payable(ctx.pool));
        strategy = IStrategy(ctx.strategy);
        router = LendingRouterStrategy(payable(ctx.strategy));

        // Ship-paused: bring supply live, and grant the operational roles the tests exercise.
        _grantStrategyRoleViaTimelock(router.SUPPLY_PAUSE_ROLE(), NODE_OPERATOR);
        _grantStrategyRoleViaTimelock(router.SUPPLY_RESUME_ROLE(), NODE_OPERATOR);
        _grantStrategyRoleViaTimelock(router.VENUE_MANAGER_ROLE(), NODE_OPERATOR);
        _grantStrategyRoleViaTimelock(router.REBALANCE_ROLE(), keeper);

        vm.prank(NODE_OPERATOR);
        router.resumeSupply();

        // Absorb live-venue rounding: supplying to real Aave can leave the aToken balance one wei
        // below the amount supplied, so a rebalance into Aave shows a 1-wei "loss". A tiny tolerance
        // covers it — see docs/lending-router-deploy.md.
        vm.prank(NODE_OPERATOR);
        router.setRebalanceToleranceBps(1);
    }

    function _supply(address user, uint256 eth, uint16 venueId) internal returns (uint256 minted) {
        core.increaseBufferedEther(steth.totalSupply() * 1 / 100);
        minted = pool.remainingMintingCapacitySharesOf(_fwd(user), eth);
        vm.prank(user);
        router.supply{value: eth}(address(0), minted, abi.encode(venueId));
    }

    function _fwd(address user) internal view returns (address) {
        return address(router.getStrategyCallForwarderAddress(user));
    }

    function testSupplyToBothVenuesAndSum() public {
        if (!isValidBlock()) vm.skip(true);

        uint256 a = _supply(USER1, 1 ether, VENUE_AAVE);
        uint256 m = _supply(USER1, 1 ether, VENUE_MORPHO);

        assertApproxEqAbs(router.venueBalanceOf(USER1, VENUE_AAVE), a, 1, "aave venue balance");
        assertEq(router.venueBalanceOf(USER1, VENUE_MORPHO), m, "morpho venue balance");
        assertApproxEqAbs(router.wstethOf(USER1), a + m, 1, "total sums across venues");
    }

    function testSelfRebalanceAaveToMorpho() public {
        if (!isValidBlock()) vm.skip(true);

        _supply(USER1, 1 ether, VENUE_AAVE);
        // Size the move against the live aToken balance, not the minted amount: Aave's ray-math
        // rounding can leave the balance one wei below what was supplied, and withdrawing more than
        // the balance reverts inside Aave.
        uint256 bal = router.venueBalanceOf(USER1, VENUE_AAVE);

        vm.prank(USER1);
        router.rebalance(USER1, VENUE_AAVE, VENUE_MORPHO, bal);

        assertEq(router.venueBalanceOf(USER1, VENUE_AAVE), 0, "aave drained");
        assertEq(router.venueBalanceOf(USER1, VENUE_MORPHO), bal, "moved to morpho");
    }

    function testCrossVenueExit() public {
        if (!isValidBlock()) vm.skip(true);

        uint256 a = _supply(USER1, 1 ether, VENUE_AAVE);
        uint256 m = _supply(USER1, 1 ether, VENUE_MORPHO);
        uint256 total = router.wstethOf(USER1);

        vm.prank(USER1);
        router.requestExitByWsteth(total, "");

        assertEq(router.venueBalanceOf(USER1, VENUE_AAVE), 0);
        assertEq(router.venueBalanceOf(USER1, VENUE_MORPHO), 0);
        assertApproxEqAbs(IERC20Like(WSTETH).balanceOf(_fwd(USER1)), a + m, 2, "raw wstETH back at forwarder");
    }

    function testKeeperRebalanceCooldown() public {
        if (!isValidBlock()) vm.skip(true);

        vm.prank(NODE_OPERATOR);
        router.setMinRebalanceInterval(1 hours);

        _supply(USER1, 1 ether, VENUE_AAVE);
        uint256 bal = router.venueBalanceOf(USER1, VENUE_AAVE); // live balance (see rebalance test)

        uint256 t0 = block.timestamp;
        vm.prank(keeper);
        router.rebalance(USER1, VENUE_AAVE, VENUE_MORPHO, bal);

        // Morpho is exact 1:1, so the return leg can use the Morpho balance directly.
        uint256 morphoBal = router.venueBalanceOf(USER1, VENUE_MORPHO);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(LendingRouterStrategy.RebalanceCooldown.selector, USER1, t0 + 1 hours));
        router.rebalance(USER1, VENUE_MORPHO, VENUE_AAVE, morphoBal);

        vm.warp(t0 + 1 hours);
        vm.prank(keeper);
        router.rebalance(USER1, VENUE_MORPHO, VENUE_AAVE, morphoBal);
        assertApproxEqAbs(router.venueBalanceOf(USER1, VENUE_AAVE), morphoBal, 1, "back on aave");
    }

    function testRevertSupplyWhilePaused() public {
        if (!isValidBlock()) vm.skip(true);

        vm.prank(NODE_OPERATOR);
        router.pauseSupply();

        vm.prank(USER1);
        vm.expectRevert(LendingRouterStrategy.SupplyFailed.selector);
        router.supply{value: 1 ether}(address(0), 0, "");
    }
}

interface IERC20Like {
    function balanceOf(address) external view returns (uint256);
}
