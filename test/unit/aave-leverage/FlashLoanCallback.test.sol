// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {ISwapAdapter} from "src/interfaces/ISwapAdapter.sol";
import {AaveLeverageStrategy} from "src/strategy/AaveLeverageStrategy.sol";

import {SetupAaveLeverageStrategy} from "./SetupAaveLeverageStrategy.sol";

/**
 * @notice `executeOperation` is the strategy's most sensitive entry point: it moves user
 *         collateral and opens debt on the forwarder's behalf, so anything other than a genuine
 *         self-initiated Aave callback must be rejected.
 */
contract AaveLeverageStrategyFlashLoanCallbackTest is SetupAaveLeverageStrategy {
    uint8 internal constant OP_BUILD = 1;
    uint8 internal constant OP_UNWIND = 2;

    address public attacker;

    function setUp() public override {
        super.setUp();
        attacker = makeAddr("attacker");
        _openBasePosition(alice, 4 ether);
    }

    function _buildParams(address forwarder) internal pure returns (bytes memory) {
        return abi.encode(OP_BUILD, forwarder, address(0), uint256(1 ether));
    }

    // =================================================================================
    // CALLER AUTHORIZATION
    // =================================================================================

    /// @dev Only AAVE_POOL may invoke the callback. Otherwise anyone could drive a build/unwind
    /// against another user's forwarder without any flash loan actually existing.
    function test_ExecuteOperation_RevertWhenCallerIsNotAavePool() public {
        bytes memory params = _buildParams(_forwarderOf(alice));

        vm.prank(attacker);
        vm.expectRevert(
            abi.encodeWithSelector(
                AaveLeverageStrategy.UnauthorizedFlashLoanCallback.selector, attacker, address(strategy)
            )
        );
        strategy.executeOperation(address(weth), 1 ether, 0, address(strategy), params);
    }

    /// @dev The initiator must be this strategy: a third party could otherwise take out their own
    /// flash loan naming the strategy as receiver and steer the callback.
    function test_ExecuteOperation_RevertWhenInitiatorIsNotStrategy() public {
        bytes memory params = _buildParams(_forwarderOf(alice));

        vm.prank(address(aavePool));
        vm.expectRevert(
            abi.encodeWithSelector(
                AaveLeverageStrategy.UnauthorizedFlashLoanCallback.selector, address(aavePool), attacker
            )
        );
        strategy.executeOperation(address(weth), 1 ether, 0, attacker, params);
    }

    function test_ExecuteOperation_RevertWhenBothCallerAndInitiatorAreWrong() public {
        bytes memory params = _buildParams(_forwarderOf(alice));

        vm.prank(attacker);
        vm.expectRevert(
            abi.encodeWithSelector(AaveLeverageStrategy.UnauthorizedFlashLoanCallback.selector, attacker, attacker)
        );
        strategy.executeOperation(address(weth), 1 ether, 0, attacker, params);
    }

    function testFuzz_ExecuteOperation_RevertForAnyOtherCaller(address caller) public {
        vm.assume(caller != address(aavePool));
        bytes memory params = _buildParams(_forwarderOf(alice));

        vm.prank(caller);
        vm.expectRevert(
            abi.encodeWithSelector(
                AaveLeverageStrategy.UnauthorizedFlashLoanCallback.selector, caller, address(strategy)
            )
        );
        strategy.executeOperation(address(weth), 1 ether, 0, address(strategy), params);
    }

    // =================================================================================
    // OPERATION DISCRIMINATOR
    // =================================================================================

    /// @dev An unrecognized op must revert rather than fall through to either leg.
    function test_ExecuteOperation_RevertOnUnknownOperation() public {
        uint8 unknownOp = 7;
        bytes memory params = abi.encode(unknownOp, _forwarderOf(alice), address(0), uint256(1));

        vm.prank(address(aavePool));
        vm.expectRevert(abi.encodeWithSelector(AaveLeverageStrategy.UnknownFlashLoanOperation.selector, unknownOp));
        strategy.executeOperation(address(weth), 1 ether, 0, address(strategy), params);
    }

    function test_ExecuteOperation_RevertOnZeroOperation() public {
        bytes memory params = abi.encode(uint8(0), _forwarderOf(alice), address(0), uint256(1));

        vm.prank(address(aavePool));
        vm.expectRevert(abi.encodeWithSelector(AaveLeverageStrategy.UnknownFlashLoanOperation.selector, uint8(0)));
        strategy.executeOperation(address(weth), 1 ether, 0, address(strategy), params);
    }

    function testFuzz_ExecuteOperation_RevertOnAnyOpOutsideBuildAndUnwind(uint8 op) public {
        vm.assume(op != OP_BUILD && op != OP_UNWIND);
        bytes memory params = abi.encode(op, _forwarderOf(alice), address(0), uint256(1));

        vm.prank(address(aavePool));
        vm.expectRevert(abi.encodeWithSelector(AaveLeverageStrategy.UnknownFlashLoanOperation.selector, op));
        strategy.executeOperation(address(weth), 1 ether, 0, address(strategy), params);
    }

    // =================================================================================
    // REENTRANCY
    // =================================================================================

    /**
     * @dev The unwind leg hands control to an external swap adapter while the flash loan is still
     * in flight and `requestExitByWsteth`'s `nonReentrant` lock is held. A malicious or compromised
     * adapter re-entering the strategy at that moment must be rejected — otherwise it could unwind
     * the same collateral twice against one repayment. The adapter is immutable per strategy, so
     * this deploys a second strategy wired to a hostile adapter.
     */
    function test_RequestExit_UnwindIsNonReentrantAgainstAHostileSwapAdapter() public {
        HostileSwapAdapter hostile = new HostileSwapAdapter(address(weth), address(wsteth), WSTETH_PRICE_IN_WETH_RAY);

        // Give the hostile adapter WETH to pay out swaps, so the swap itself is not the blocker.
        vm.startPrank(liquidityProvider);
        weth.deposit{value: 100 ether}();
        weth.transfer(address(hostile), 100 ether);
        vm.stopPrank();

        AaveLeverageStrategy victim = _deployStrategyWithAdapter(address(hostile));
        hostile.arm(victim);

        // Open a leveraged position on the victim strategy.
        uint256 base = pool.remainingMintingCapacitySharesOf(
            address(victim.getStrategyCallForwarderAddress(alice)), 4 ether
        );
        vm.prank(alice);
        victim.supply{value: 4 ether}(address(0), base, "");

        uint256 extra =
            pool.remainingMintingCapacitySharesOf(address(victim.getStrategyCallForwarderAddress(alice)), 1 ether);
        vm.prank(alice);
        victim.supply(address(0), 0, abi.encode(uint256(1 ether), extra));

        uint256 debt = victim.debtWethOf(alice);
        uint256 repayWeth = debt / 2;
        uint256 wstethToSwap = ((repayWeth * 1e27) / WSTETH_PRICE_IN_WETH_RAY) * 102 / 100;
        bytes memory params = abi.encode(repayWeth, wstethToSwap, uint256(0));

        vm.prank(alice);
        vm.expectRevert(AaveLeverageStrategy.Reentrant.selector);
        victim.requestExitByWsteth(wstethToSwap * 2, params);
    }

    function _deployStrategyWithAdapter(address adapter) internal returns (AaveLeverageStrategy deployed) {
        AaveLeverageStrategy.AaveLeverageConfig memory cfg = _config(false, MIN_HEALTH_FACTOR_WAD);
        cfg.swapAdapter = ISwapAdapter(adapter);

        AaveLeverageStrategy impl = new AaveLeverageStrategy(cfg);
        deployed = AaveLeverageStrategy(payable(new ERC1967Proxy(address(impl), "")));
        deployed.initialize(owner, owner);
    }
}

/// @dev Behaves like MockSwapAdapter but re-enters the strategy once, mid-swap, while the unwind's
/// reentrancy lock is held.
contract HostileSwapAdapter is ISwapAdapter {
    using SafeERC20 for IERC20;

    IERC20 public immutable WETH;
    IERC20 public immutable WSTETH;
    uint256 public immutable PRICE_RAY;

    AaveLeverageStrategy public target;
    bool internal fired;

    constructor(address weth_, address wsteth_, uint256 priceRay_) {
        WETH = IERC20(weth_);
        WSTETH = IERC20(wsteth_);
        PRICE_RAY = priceRay_;
    }

    function arm(AaveLeverageStrategy target_) external {
        target = target_;
    }

    function swapExactInput(address tokenIn, address tokenOut, uint256 amountIn, uint256, address recipient)
        external
        returns (uint256 amountOut)
    {
        if (!fired) {
            fired = true;
            // Re-entry attempt: a second exit while the first is still settling.
            target.requestExitByWsteth(1 ether, "");
        }

        amountOut = (amountIn * PRICE_RAY) / 1e27;
        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);
        IERC20(tokenOut).safeTransfer(recipient, amountOut);
    }
}
