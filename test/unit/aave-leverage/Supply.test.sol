// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {AaveLeverageStrategy} from "src/strategy/AaveLeverageStrategy.sol";

import {SetupAaveLeverageStrategy} from "./SetupAaveLeverageStrategy.sol";

contract AaveLeverageStrategySupplyTest is SetupAaveLeverageStrategy {
    // =================================================================================
    // SUPPLY-ONLY (Phase 2 behaviour, params empty)
    // =================================================================================

    function test_Supply_EthOnly_MintsStvToForwarder() public {
        vm.prank(alice);
        uint256 stv = strategy.supply{value: 1 ether}(address(0), 0, "");

        assertGt(stv, 0);
        assertEq(strategy.stvOf(alice), stv);
        assertEq(strategy.wstethOf(alice), 0);
        assertEq(strategy.debtWethOf(alice), 0);
    }

    function test_Supply_MintsAndSuppliesCollateral() public {
        uint256 wstethSupplied = _openBasePosition(alice, 1 ether);

        assertGt(wstethSupplied, 0);
        assertEq(strategy.wstethOf(alice), wstethSupplied, "collateral should be held as aWSTETH");
        assertEq(strategy.mintedStethSharesOf(alice), wstethSupplied);
        assertEq(strategy.debtWethOf(alice), 0, "supply-only must open no debt");
        assertEq(wsteth.balanceOf(_forwarderOf(alice)), 0, "nothing left unsupplied");
    }

    /// @dev No debt means no liquidation risk, which Aave reports as an infinite health factor.
    function test_HealthFactor_IsMaxWithoutDebt() public {
        _openBasePosition(alice, 1 ether);

        assertEq(strategy.healthFactorOf(alice), type(uint256).max);
    }

    function test_Supply_RevertWhenNothingSupplied() public {
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(AaveLeverageStrategy.ZeroArgument.selector, "msg.value, assets and params")
        );
        strategy.supply(address(0), 0, "");
    }

    function test_Supply_RevertWhenPaused() public {
        vm.prank(owner);
        strategy.pauseSupply();

        bytes32 supplyFeature = strategy.SUPPLY_FEATURE();

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSignature("FeaturePauseEnforced(bytes32)", supplyFeature));
        strategy.supply{value: 1 ether}(address(0), 0, "");
    }

    function test_Supply_RevertWhenNotAllowListed() public {
        AaveLeverageStrategy gated = _deployStrategy(true, MIN_HEALTH_FACTOR_WAD);

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSignature("NotAllowListed(address)", alice));
        gated.supply{value: 1 ether}(address(0), 0, "");
    }

    // =================================================================================
    // LEVERAGE BUILD
    // =================================================================================

    /// @dev The build leg flash-borrows WETH, unwraps it, stakes it through the pool's own
    /// depositETH (so the stake is real, not bought on a DEX), mints wstETH against that new
    /// stake, supplies it as extra collateral, then borrows WETH to repay the flash loan.
    function test_Supply_BuildsLeverage() public {
        uint256 baseWsteth = _openBasePosition(alice, 4 ether);

        uint256 flashBorrowWeth = 1 ether;
        uint256 extraMint = _mintableFor(alice, flashBorrowWeth);
        assertGt(extraMint, 0);

        vm.prank(alice);
        strategy.supply(address(0), 0, abi.encode(flashBorrowWeth, extraMint));

        assertEq(strategy.wstethOf(alice), baseWsteth + extraMint, "collateral should grow by the minted wstETH");
        assertGt(strategy.debtWethOf(alice), flashBorrowWeth, "debt covers the flash loan plus its premium");
        assertLt(strategy.healthFactorOf(alice), type(uint256).max, "position now carries debt");
        assertGe(strategy.healthFactorOf(alice), MIN_HEALTH_FACTOR_WAD);
    }

    function test_Supply_BuildEmitsLeverageBuilt() public {
        _openBasePosition(alice, 4 ether);

        uint256 flashBorrowWeth = 1 ether;
        uint256 extraMint = _mintableFor(alice, flashBorrowWeth);

        vm.expectEmit(true, true, true, true);
        emit AaveLeverageStrategy.LeverageBuilt(alice, flashBorrowWeth, extraMint);

        vm.prank(alice);
        strategy.supply(address(0), 0, abi.encode(flashBorrowWeth, extraMint));
    }

    /// @dev The strategy borrows in the forwarder's name via Aave credit delegation. The grant is
    /// made per transaction for exactly the amount owed and consumed by the borrow, so a forwarder
    /// holds no standing borrow authority — the state a compromised or upgraded strategy would
    /// otherwise be able to draw on.
    function test_Supply_BuildLeavesNoStandingBorrowDelegation() public {
        _openBasePosition(alice, 4 ether);
        address fwd = _forwarderOf(alice);

        assertEq(debtWeth.borrowAllowance(fwd, address(strategy)), 0, "no delegation before the build");

        uint256 flashBorrowWeth = 1 ether;
        bytes memory params = abi.encode(flashBorrowWeth, _mintableFor(alice, flashBorrowWeth));

        vm.prank(alice);
        strategy.supply(address(0), 0, params);

        assertGt(strategy.debtWethOf(alice), 0, "the build must actually have borrowed");
        assertEq(debtWeth.borrowAllowance(fwd, address(strategy)), 0, "delegation must be fully spent by the borrow");
    }

    /// @dev Each build grants its own delegation, so a second one works with nothing left over from
    /// the first.
    function test_Supply_BuildTwiceGrantsDelegationEachTime() public {
        _openBasePosition(alice, 8 ether);
        address fwd = _forwarderOf(alice);

        uint256 flash = 1 ether;
        vm.startPrank(alice);
        strategy.supply(address(0), 0, abi.encode(flash, _mintableFor(alice, flash)));
        uint256 debtAfterFirst = strategy.debtWethOf(alice);
        assertEq(debtWeth.borrowAllowance(fwd, address(strategy)), 0, "nothing left standing after the first");

        strategy.supply(address(0), 0, abi.encode(flash, _mintableFor(alice, flash)));
        vm.stopPrank();

        assertGt(strategy.debtWethOf(alice), debtAfterFirst, "second build adds more debt");
        assertEq(debtWeth.borrowAllowance(fwd, address(strategy)), 0, "nothing left standing after the second");
    }

    /// @dev Base collateral and leverage can be opened in a single call.
    function test_Supply_BaseAndLeverageInOneCall() public {
        uint256 baseMint = _mintableFor(alice, 4 ether);
        uint256 flashBorrowWeth = 1 ether;

        // Capacity for the leveraged leg is unlocked by the flash-borrowed ETH itself, on top of
        // the base deposit that is funded in the same call.
        uint256 extraMint = _mintableFor(alice, 4 ether + flashBorrowWeth) - baseMint;

        vm.prank(alice);
        uint256 stv = strategy.supply{value: 4 ether}(address(0), baseMint, abi.encode(flashBorrowWeth, extraMint));

        assertGt(stv, 0);
        assertEq(strategy.wstethOf(alice), baseMint + extraMint);
        assertGt(strategy.debtWethOf(alice), 0);
    }

    /// @dev A zero flash-borrow amount means "no leverage", even with non-empty params.
    function test_Supply_ZeroFlashBorrowSkipsLeverage() public {
        uint256 baseWsteth = _openBasePosition(alice, 1 ether);

        vm.prank(alice);
        strategy.supply{value: 1 ether}(address(0), 0, abi.encode(uint256(0), uint256(0)));

        assertEq(strategy.debtWethOf(alice), 0);
        assertEq(strategy.wstethOf(alice), baseWsteth);
    }

    // =================================================================================
    // BUILD SAFETY GATES
    // =================================================================================

    /// @dev The pool's own minting-capacity check is the safety net against an over-ambitious
    /// wstethToMint — the build reverts rather than under-collateralizing the vault.
    function test_Supply_BuildRevertWhenMintExceedsPoolCapacity() public {
        _openBasePosition(alice, 4 ether);

        uint256 flashBorrowWeth = 1 ether;
        uint256 tooMuch = _mintableFor(alice, flashBorrowWeth) + 1 ether;

        vm.prank(alice);
        vm.expectRevert();
        strategy.supply(address(0), 0, abi.encode(flashBorrowWeth, tooMuch));
    }

    /// @dev Borrowing enough to breach the floor must revert the whole transaction, leaving the
    /// position exactly as it was.
    function test_Supply_BuildRevertWhenHealthFactorWouldBreachFloor() public {
        AaveLeverageStrategy strict = strategy;

        uint256 baseWsteth = _openBasePosition(alice, 1 ether);

        // Borrow far more than the fresh stake can back: minting almost nothing against the new
        // ETH leaves the debt uncollateralized relative to the floor.
        uint256 flashBorrowWeth = 1 ether;

        vm.prank(alice);
        vm.expectRevert();
        strict.supply(address(0), 0, abi.encode(flashBorrowWeth, uint256(1)));

        assertEq(strict.wstethOf(alice), baseWsteth, "failed build must not change collateral");
        assertEq(strict.debtWethOf(alice), 0, "failed build must not leave debt behind");
    }

    function test_Supply_BuildRevertWhenAaveLacksFlashLoanLiquidity() public {
        _openBasePosition(alice, 4 ether);

        uint256 tooLarge = AAVE_WETH_LIQUIDITY + 1 ether;
        bytes memory params = abi.encode(tooLarge, _mintableFor(alice, tooLarge));

        vm.prank(alice);
        vm.expectRevert();
        strategy.supply(address(0), 0, params);
    }
}
