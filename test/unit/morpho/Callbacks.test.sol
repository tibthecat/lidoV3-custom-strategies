// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

import {ISwapAdapter} from "src/interfaces/ISwapAdapter.sol";
import {MorphoLeverageStrategy} from "src/strategy/MorphoLeverageStrategy.sol";

import {SetupMorphoLeverageStrategy} from "./SetupMorphoLeverageStrategy.sol";

/// @notice Swap adapter that re-enters the strategy's unwind() mid-swap, to prove the reentrancy
/// guard trips through the Morpho repay callback.
contract ReentrantSwapAdapter is ISwapAdapter {
    MorphoLeverageStrategy public strategy;

    function setStrategy(MorphoLeverageStrategy _strategy) external {
        strategy = _strategy;
    }

    function swapExactInput(address, address, uint256, uint256, address) external returns (uint256) {
        MorphoLeverageStrategy.LeverageParams memory p;
        p.borrowWeth = 1;
        p.deadline = type(uint256).max;
        strategy.unwind(1, p); // must revert with Reentrant before doing anything
        return 0;
    }
}

contract MorphoLeverageStrategyCallbacksTest is SetupMorphoLeverageStrategy {
    function setUp() public override {
        super.setUp();
        bytes32 resumeRole = strategy.LEVERAGE_RESUME_ROLE();
        vm.startPrank(owner);
        strategy.grantRole(resumeRole, owner);
        strategy.resumeLeverage();
        vm.stopPrank();
    }

    // ---- callback caller / in-flight guards ----

    function test_OnSupplyCollateral_RevertWhenCallerNotMorpho() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(MorphoLeverageStrategy.UnauthorizedCallback.selector, alice));
        strategy.onMorphoSupplyCollateral(1 ether, "");
    }

    function test_OnRepay_RevertWhenCallerNotMorpho() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(MorphoLeverageStrategy.UnauthorizedCallback.selector, alice));
        strategy.onMorphoRepay(1 ether, "");
    }

    function test_OnSupplyCollateral_RevertWhenNoOperationInFlight() public {
        vm.prank(address(morpho));
        vm.expectRevert(abi.encodeWithSelector(MorphoLeverageStrategy.NoOperationInFlight.selector, uint8(1)));
        strategy.onMorphoSupplyCollateral(1 ether, "");
    }

    function test_OnRepay_RevertWhenNoOperationInFlight() public {
        vm.prank(address(morpho));
        vm.expectRevert(abi.encodeWithSelector(MorphoLeverageStrategy.NoOperationInFlight.selector, uint8(2)));
        strategy.onMorphoRepay(1 ether, "");
    }

    // ---- reentrancy through the repay callback ----

    function test_Unwind_ReentrancyThroughCallbackReverts() public {
        ReentrantSwapAdapter hostile = new ReentrantSwapAdapter();

        MorphoLeverageStrategy.MorphoLeverageConfig memory cfg = _config(false, MIN_HEALTH_FACTOR_WAD);
        cfg.swapAdapter = ISwapAdapter(address(hostile));

        MorphoLeverageStrategy s = new MorphoLeverageStrategy(cfg);
        s = MorphoLeverageStrategy(payable(new ERC1967Proxy(address(s), "")));
        s.initialize(owner, owner);
        vm.startPrank(owner);
        s.grantRole(s.SUPPLY_RESUME_ROLE(), owner);
        s.grantRole(s.LEVERAGE_RESUME_ROLE(), owner);
        s.resumeSupply();
        s.resumeLeverage();
        vm.stopPrank();
        hostile.setStrategy(s);

        address fwd = address(s.getStrategyCallForwarderAddress(alice));

        // Build a levered position on `s` (build does not touch the swap adapter).
        uint256 base = pool.remainingMintingCapacitySharesOf(fwd, 10 ether);
        vm.prank(alice);
        s.supply{value: 10 ether}(address(0), base, "");

        uint256 levered = pool.remainingMintingCapacitySharesOf(fwd, 20 ether);
        MorphoLeverageStrategy.LeverageParams memory pb;
        pb.borrowWeth = 20 ether;
        pb.wstethToMintFromBorrow = levered;
        pb.minCollateralAfter = base + levered;
        pb.maxDebtAfter = 20 ether;
        pb.deadline = block.timestamp;
        vm.prank(alice);
        s.supplyLeveraged(address(0), 0, pb);

        // Unwind: the callback calls the hostile adapter, which re-enters unwind().
        MorphoLeverageStrategy.LeverageParams memory pu;
        pu.borrowWeth = 20 ether;
        pu.wstethToSwap = 18 ether;
        pu.minSwapOut = 0;
        pu.deadline = block.timestamp;
        vm.prank(alice);
        vm.expectRevert(MorphoLeverageStrategy.Reentrant.selector);
        s.unwind(18 ether, pu);
    }
}
