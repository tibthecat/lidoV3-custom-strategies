// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";

import {AaveStrategy} from "src/strategy/AaveStrategy.sol";
import {WithdrawalQueue} from "src/WithdrawalQueue.sol";

/**
 * @title InteractAaveStrategy
 * @notice One script covering the full manual test loop for a deployed AaveStrategy pool on a live
 *         network (e.g. Hoodi): supply, mint+supply-to-Aave, position checks, and the full exit
 *         path (Aave withdraw -> burn -> pool withdrawal request -> finalize -> claim). Replaces
 *         hand-typed `cast send`/`cast call` invocations with a single reusable entrypoint.
 *
 * Usage: set ACTION plus the action's specific env vars, then run with --sig 'run()'. Every action
 *        that writes state broadcasts; `check` is read-only (no --private-key/--broadcast needed).
 *
 *   ACTION=check \
 *     USER=0x... \
 *     forge script script/InteractAaveStrategy.s.sol:InteractAaveStrategy --rpc-url $RPC_URL --sig 'run()'
 *
 *   ACTION=supply AMOUNT_ETH=0.05 WSTETH_TO_MINT=0 \
 *     forge script script/InteractAaveStrategy.s.sol:InteractAaveStrategy --rpc-url $RPC_URL --broadcast --private-key $PRIVATE_KEY --sig 'run()'
 *
 * Optional env vars (default to this repo's live Hoodi Aave deployment, deployments/aave-pool-latest.json):
 *   STRATEGY           - AaveStrategy proxy address
 *   WITHDRAWAL_QUEUE    - WithdrawalQueue proxy address
 *
 * Required env vars per ACTION:
 *   check               : USER
 *   supply              : AMOUNT_ETH (wei-denominated ether string, e.g. "0.05ether" not supported -
 *                          pass raw wei via AMOUNT_ETH_WEI instead, or AMOUNT_ETH as a decimal ether amount),
 *                          WSTETH_TO_MINT (wstETH amount to mint+supply to Aave; 0 to just deposit)
 *   request-exit        : WSTETH_AMOUNT
 *   finalize-exit        : REQUEST_ID (bytes32)
 *   burn-wsteth          : WSTETH_AMOUNT
 *   request-withdrawal   : RECIPIENT, STV_AMOUNT, STETH_SHARES_TO_REBALANCE (0 if unsure)
 *   finalize-queue       : MAX_REQUESTS (e.g. 10)
 *   claim-withdrawal     : RECIPIENT, REQUEST_ID (uint256)
 *
 * @dev Every write action here needs the vault's oracle report to be fresh (VaultHub/WithdrawalQueue
 *      both check this). If a call reverts unexpectedly, run CheckReportFreshness.s.sol /
 *      UpdateVaultData.s.sol against the vault first.
 */
contract InteractAaveStrategy is Script {
    function _strategy() internal view returns (AaveStrategy) {
        return AaveStrategy(vm.envOr("STRATEGY", 0x088f0Ea91E700d8f7B7Aeb2d032822357d565dC1));
    }

    function _withdrawalQueue() internal view returns (WithdrawalQueue) {
        return WithdrawalQueue(payable(vm.envOr("WITHDRAWAL_QUEUE", 0x2f0Dd891E47542Aa2732CA15F81C6c62De20a592)));
    }

    function run() external {
        string memory action = vm.envString("ACTION");
        bytes32 a = keccak256(bytes(action));

        if (a == keccak256(bytes("check"))) {
            check();
        } else if (a == keccak256(bytes("supply"))) {
            supply();
        } else if (a == keccak256(bytes("request-exit"))) {
            requestExit();
        } else if (a == keccak256(bytes("finalize-exit"))) {
            finalizeExit();
        } else if (a == keccak256(bytes("burn-wsteth"))) {
            burnWsteth();
        } else if (a == keccak256(bytes("request-withdrawal"))) {
            requestWithdrawal();
        } else if (a == keccak256(bytes("finalize-queue"))) {
            finalizeQueue();
        } else if (a == keccak256(bytes("claim-withdrawal"))) {
            claimWithdrawal();
        } else {
            revert(
                string.concat(
                    "Unknown ACTION: ",
                    action,
                    " (expected one of: check, supply, request-exit, finalize-exit, burn-wsteth, request-withdrawal, finalize-queue, claim-withdrawal)"
                )
            );
        }
    }

    /// @notice Read-only position dump for USER. No broadcast needed.
    function check() public view {
        AaveStrategy strategy = _strategy();
        address user = vm.envAddress("USER");

        console2.log("=== Position for", user, "===");
        console2.log("stvOf:                              ", strategy.stvOf(user));
        console2.log("mintedStethSharesOf:                 ", strategy.mintedStethSharesOf(user));
        console2.log("wstethOf (aWSTETH balance at forwarder):", strategy.wstethOf(user));
        console2.log(
            "remainingMintingCapacitySharesOf(0):  ", strategy.remainingMintingCapacitySharesOf(user, 0)
        );
        console2.log("forwarder address:                  ", address(strategy.getStrategyCallForwarderAddress(user)));
    }

    /// @notice Deposits AMOUNT_ETH_WEI wei of ETH (0 to skip) and/or mints+supplies WSTETH_TO_MINT to Aave.
    function supply() public {
        AaveStrategy strategy = _strategy();
        uint256 amountEthWei = vm.envOr("AMOUNT_ETH_WEI", uint256(0));
        uint256 wstethToMint = vm.envOr("WSTETH_TO_MINT", uint256(0));
        address referral = vm.envOr("REFERRAL", address(0));

        require(amountEthWei > 0 || wstethToMint > 0, "set AMOUNT_ETH_WEI and/or WSTETH_TO_MINT");

        vm.startBroadcast();
        uint256 stv = strategy.supply{value: amountEthWei}(referral, wstethToMint, "");
        vm.stopBroadcast();

        console2.log("supply() done. stv minted:", stv);
    }

    /// @notice Withdraws WSTETH_AMOUNT of aWSTETH from Aave back to raw wstETH at the caller's forwarder.
    function requestExit() public {
        AaveStrategy strategy = _strategy();
        uint256 wstethAmount = vm.envUint("WSTETH_AMOUNT");

        vm.startBroadcast();
        bytes32 requestId = strategy.requestExitByWsteth(wstethAmount, "");
        vm.stopBroadcast();

        console2.log("requestExitByWsteth() done. Simulated requestId (see WARNING below):");
        console2.logBytes32(requestId);
        console2.log(
            "WARNING: requestId depends on block.timestamp, which differs between this local simulation"
        );
        console2.log(
            "and the real mined tx when using --broadcast. Do NOT trust the value above for finalize-exit -"
        );
        console2.log(
            "instead decode the actual StrategyExitRequested event from the broadcast tx receipt (first 32"
        );
        console2.log("bytes of the log's `data` field), e.g. via `cast receipt <tx hash> --rpc-url $RPC_URL`.");
    }

    /// @notice Bookkeeping-only completion of a prior requestExit (Aave's withdraw is synchronous,
    ///         so the funds already moved - see AaveStrategy's doc comment).
    function finalizeExit() public {
        AaveStrategy strategy = _strategy();
        bytes32 requestId = vm.envBytes32("REQUEST_ID");

        vm.startBroadcast();
        strategy.finalizeRequestExit(requestId);
        vm.stopBroadcast();

        console2.log("finalizeRequestExit() done for requestId:");
        console2.logBytes32(requestId);
    }

    /// @notice Burns WSTETH_AMOUNT of raw wstETH held at the caller's forwarder against the pool's
    ///         minted-stETH-share debt. Expects wstETH already sitting there (e.g. from requestExit).
    function burnWsteth() public {
        AaveStrategy strategy = _strategy();
        uint256 wstethAmount = vm.envUint("WSTETH_AMOUNT");

        vm.startBroadcast();
        strategy.burnWsteth(wstethAmount);
        vm.stopBroadcast();

        console2.log("burnWsteth() done for amount:", wstethAmount);
    }

    /// @notice Requests a pool-level stv withdrawal via the underlying WithdrawalQueue, owned by
    ///         RECIPIENT (who must later call claimWithdrawal directly, once finalized).
    function requestWithdrawal() public {
        AaveStrategy strategy = _strategy();
        address recipient = vm.envAddress("RECIPIENT");
        uint256 stvAmount = vm.envUint("STV_AMOUNT");
        uint256 stethSharesToRebalance = vm.envOr("STETH_SHARES_TO_REBALANCE", uint256(0));

        vm.startBroadcast();
        uint256 requestId = strategy.requestWithdrawalFromPool(recipient, stvAmount, stethSharesToRebalance);
        vm.stopBroadcast();

        console2.log("requestWithdrawalFromPool() done. WithdrawalQueue requestId:", requestId);
        console2.log("  owner (must call claim-withdrawal):", recipient);
    }

    /// @notice Finalizes up to MAX_REQUESTS pending WithdrawalQueue requests. Requires the caller to
    ///         hold FINALIZE_ROLE (granted to vaultConfig.nodeOperator at deploy time) and a fresh
    ///         oracle report.
    function finalizeQueue() public {
        WithdrawalQueue wq = _withdrawalQueue();
        uint256 maxRequests = vm.envOr("MAX_REQUESTS", uint256(10));
        address gasCostCoverageRecipient = vm.envOr("GAS_COST_COVERAGE_RECIPIENT", msg.sender);

        vm.startBroadcast();
        uint256 finalized = wq.finalize(maxRequests, gasCostCoverageRecipient);
        vm.stopBroadcast();

        console2.log("finalize() done. requests finalized:", finalized);
    }

    /// @notice Claims a finalized WithdrawalQueue request, sending ETH to RECIPIENT. Must be called
    ///         by the request's owner (whichever address was passed as RECIPIENT to request-withdrawal).
    function claimWithdrawal() public {
        WithdrawalQueue wq = _withdrawalQueue();
        address recipient = vm.envAddress("RECIPIENT");
        uint256 requestId = vm.envUint("REQUEST_ID");

        vm.startBroadcast();
        uint256 claimedEth = wq.claimWithdrawal(recipient, requestId);
        vm.stopBroadcast();

        console2.log("claimWithdrawal() done. ETH claimed:", claimedEth);
    }
}
