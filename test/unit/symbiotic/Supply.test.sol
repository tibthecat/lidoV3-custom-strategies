// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Vm} from "forge-std/Vm.sol";

import {IStrategy} from "src/interfaces/IStrategy.sol";
import {SymbioticStrategy} from "src/strategy/SymbioticStrategy.sol";

import {SetupSymbioticStrategy} from "./SetupSymbioticStrategy.sol";

contract SymbioticStrategySupplyTest is SetupSymbioticStrategy {
    // =================================================================================
    // ETH-ONLY SUPPLY
    // =================================================================================

    function test_Supply_EthOnly_MintsStvToForwarder() public {
        uint256 depositAmount = 1 ether;

        vm.prank(alice);
        uint256 stv = strategy.supply{value: depositAmount}(address(0), 0, "");

        assertGt(stv, 0);
        assertEq(strategy.stvOf(alice), stv, "stv is credited to the forwarder, not the user");
        assertEq(pool.balanceOf(alice), 0, "user must not hold stv directly");
        assertEq(strategy.wstethOf(alice), 0, "no wstETH deposited when wstethToMint is 0");
        assertEq(strategy.mintedStethSharesOf(alice), 0);
    }

    function test_Supply_DeploysForwarderLazilyAtPredictedAddress() public {
        address predicted = _forwarderOf(alice);
        assertEq(predicted.code.length, 0);

        vm.prank(alice);
        strategy.supply{value: 1 ether}(address(0), 0, "");

        assertGt(predicted.code.length, 0, "forwarder should be deployed on first supply");
    }

    // =================================================================================
    // ETH + MINT SUPPLY
    // =================================================================================

    function test_Supply_MintsWstethAndDepositsIntoVault() public {
        uint256 depositAmount = 1 ether;
        uint256 wstethToMint = _mintableFor(alice, depositAmount);
        assertGt(wstethToMint, 0);

        vm.prank(alice);
        uint256 stv = strategy.supply{value: depositAmount}(address(0), wstethToMint, "");

        assertGt(stv, 0);
        assertEq(strategy.mintedStethSharesOf(alice), wstethToMint, "pool debt should equal minted wstETH");

        // wstethOf reads the live active balance in the vault (1:1 in the mock).
        assertEq(strategy.wstethOf(alice), wstethToMint, "active balance should track the deposited wstETH");
        assertEq(symbioticVault.activeBalanceOf(_forwarderOf(alice)), wstethToMint);

        // Nothing should be left sitting as raw wstETH at the forwarder or in the strategy.
        assertEq(wsteth.balanceOf(_forwarderOf(alice)), 0, "all minted wstETH should be deposited into the vault");
        assertEq(wsteth.balanceOf(address(strategy)), 0, "strategy must not custody wstETH");
    }

    function test_Supply_EmitsSymbioticDepositedAndStrategySupplied() public {
        uint256 depositAmount = 1 ether;
        uint256 wstethToMint = _mintableFor(alice, depositAmount);
        bytes memory params = hex"c0ffee";

        vm.expectEmit(true, true, false, true);
        emit SymbioticStrategy.SymbioticDeposited(alice, address(0), wstethToMint);

        // stv is only known after the fact, so match on the indexed user and check the rest loosely.
        vm.expectEmit(true, false, false, false);
        emit IStrategy.StrategySupplied(alice, address(0), depositAmount, 0, wstethToMint, params);

        vm.prank(alice);
        strategy.supply{value: depositAmount}(address(0), wstethToMint, params);
    }

    /// @dev No SymbioticDeposited when there is nothing to deposit (ETH-only supply).
    function test_Supply_EthOnly_DoesNotEmitDeposited() public {
        vm.recordLogs();
        vm.prank(alice);
        strategy.supply{value: 1 ether}(address(0), 0, "");

        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 depositedSig = keccak256("SymbioticDeposited(address,address,uint256)");
        for (uint256 i = 0; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != depositedSig, "should not emit SymbioticDeposited on ETH-only supply");
        }
    }

    function test_Supply_AccumulatesAcrossCalls() public {
        uint256 first = _mintableFor(alice, 1 ether);
        vm.prank(alice);
        strategy.supply{value: 1 ether}(address(0), first, "");

        uint256 second = _mintableFor(alice, 1 ether);
        vm.prank(alice);
        strategy.supply{value: 1 ether}(address(0), second, "");

        assertEq(strategy.wstethOf(alice), first + second);
        assertEq(strategy.mintedStethSharesOf(alice), first + second);
    }

    function test_Supply_PositionsAreIsolatedPerUser() public {
        uint256 aliceMint = _mintableFor(alice, 1 ether);
        vm.prank(alice);
        strategy.supply{value: 1 ether}(address(0), aliceMint, "");

        uint256 bobMint = _mintableFor(bob, 2 ether);
        vm.prank(bob);
        strategy.supply{value: 2 ether}(address(0), bobMint, "");

        assertTrue(_forwarderOf(alice) != _forwarderOf(bob));
        assertEq(strategy.wstethOf(alice), aliceMint);
        assertEq(strategy.wstethOf(bob), bobMint);
        assertGt(strategy.stvOf(bob), strategy.stvOf(alice), "bob deposited twice as much ETH");
    }

    /// @dev wstETH can be minted against collateral the forwarder already has, with no new ETH.
    function test_Supply_MintOnly_WithoutEth() public {
        uint256 depositAmount = 4 ether;
        vm.prank(alice);
        strategy.supply{value: depositAmount}(address(0), 0, "");

        uint256 wstethToMint = _mintableFor(alice, 0);
        assertGt(wstethToMint, 0, "existing collateral should support minting");

        vm.prank(alice);
        uint256 stv = strategy.supply(address(0), wstethToMint, "");

        assertEq(stv, 0, "no stv is minted when msg.value is 0");
        assertEq(strategy.wstethOf(alice), wstethToMint);
    }

    // =================================================================================
    // REVERTS
    // =================================================================================

    function test_Supply_RevertWhenNothingSupplied() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(SymbioticStrategy.ZeroArgument.selector, "msg.value and wstethToMint"));
        strategy.supply(address(0), 0, "");
    }

    function test_Supply_RevertWhenMintExceedsCapacity() public {
        uint256 depositAmount = 1 ether;
        uint256 wstethToMint = _mintableFor(alice, depositAmount);

        vm.prank(alice);
        vm.expectRevert();
        strategy.supply{value: depositAmount}(address(0), wstethToMint + 1 ether, "");
    }

    // =================================================================================
    // PREVIEW
    // =================================================================================

    function test_PreviewSupply_TrueByDefault() public view {
        assertTrue(strategy.previewSupply(alice));
    }

    function test_PreviewSupply_FalseWhenPaused() public {
        vm.prank(owner);
        strategy.pauseSupply();

        assertFalse(strategy.previewSupply(alice));
    }

    // =================================================================================
    // ALLOWLIST
    // =================================================================================

    function test_Supply_RevertWhenNotAllowListed() public {
        SymbioticStrategy gated = _deployStrategy(true);

        assertFalse(gated.previewSupply(alice));

        vm.prank(alice);
        vm.expectRevert(SymbioticStrategy.SupplyFailed.selector);
        gated.supply{value: 1 ether}(address(0), 0, "");
    }

    function test_Supply_SucceedsOnceAllowListed() public {
        SymbioticStrategy gated = _deployStrategy(true);

        vm.prank(owner);
        gated.addToAllowList(alice);

        assertTrue(gated.previewSupply(alice));

        vm.prank(alice);
        uint256 stv = gated.supply{value: 1 ether}(address(0), 0, "");
        assertGt(stv, 0);
    }

    /// @dev The allowlist gates the *caller*, not the forwarder that ends up holding the position.
    function test_PreviewSupply_IgnoresAllowListWhenDisabled() public view {
        assertFalse(strategy.ALLOW_LIST_ENABLED());
        assertFalse(strategy.isAllowListed(alice));
        assertTrue(strategy.previewSupply(alice), "allowlist must not gate when disabled");
    }
}
