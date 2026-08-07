// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";

import {ILazyOracle} from "src/interfaces/core/ILazyOracle.sol";
import {ILidoLocator} from "src/interfaces/core/ILidoLocator.sol";
import {IVaultHub} from "src/interfaces/core/IVaultHub.sol";

/**
 * @title CheckReportFreshness
 * @notice Read-only survey of Lido V3 oracle report cadence on a live network (Phase 0.2
 *         pre-flight, see plan). No broadcast, no deployment — just eth_call reads, so it's free
 *         to run repeatedly and tells you, before deploying anything:
 *           - how long ago the oracle's last report was, and how often it seems to report
 *           - whether currently-connected vaults have a "fresh" report right now
 *         Every fork test in this repo manufactures freshness synthetically via
 *         CoreHarness.applyVaultReport (a cheatcode-only shortcut impersonating the oracle) — this
 *         script is the only way to see the *real* timing you'd actually be subject to.
 *
 * Usage:
 *   CORE_LOCATOR_ADDRESS=0xe2EF9536DAAAEBFf5b1c130957AB3E80056b06D8 \
 *     forge script script/CheckReportFreshness.s.sol:CheckReportFreshness \
 *     --rpc-url https://hoodi.drpc.org
 *
 *   # After you have your own vault deployed (Phase 1), point it at that vault specifically:
 *   CORE_LOCATOR_ADDRESS=0xe2EF9536DAAAEBFf5b1c130957AB3E80056b06D8 VAULT=0x... \
 *     forge script script/CheckReportFreshness.s.sol:CheckReportFreshness \
 *     --rpc-url https://hoodi.drpc.org
 *
 * Optional env vars:
 *   VAULT       - a specific vault address to check (e.g. your own, once deployed)
 *   SAMPLE_SIZE - how many already-connected vaults to sample if VAULT is unset (default 5)
 *
 * @dev Vault enumeration/report reads use IVaultHub.vaultByIndex/vaultConnection/latestReport
 *      rather than ILazyOracle.batchVaultsInfo: the latter's VaultInfo/QuarantineInfo struct in
 *      this repo's ILazyOracle.sol appears to have drifted from what's actually deployed on Hoodi
 *      (decodes to nonsense — zero/garbage addresses, absurd uint values — then reverts). Global
 *      cadence reads via ILazyOracle.latestReportTimestamp/latestReportData are unaffected (no
 *      struct decoding involved) and were confirmed to return sane, real values.
 */
contract CheckReportFreshness is Script {
    function run() external view {
        address locatorAddress = vm.envAddress("CORE_LOCATOR_ADDRESS");
        ILidoLocator locator = ILidoLocator(locatorAddress);

        ILazyOracle lazyOracle = ILazyOracle(locator.lazyOracle());
        IVaultHub vaultHub = IVaultHub(locator.vaultHub());

        console2.log("=== Global oracle state ===");
        console2.log("LidoLocator:      ", locatorAddress);
        console2.log("LazyOracle:       ", address(lazyOracle));
        console2.log("VaultHub:         ", address(vaultHub));
        console2.log("block.timestamp:  ", block.timestamp);
        console2.log("block.number:     ", block.number);

        uint256 latestTs = lazyOracle.latestReportTimestamp();
        console2.log("");
        console2.log("latestReportTimestamp():", latestTs);
        if (latestTs == 0) {
            console2.log("  -> no report has ever been recorded on this LazyOracle");
        } else if (latestTs > block.timestamp) {
            console2.log("  -> timestamp is in the future?? (clock skew or bad read)");
        } else {
            console2.log("  -> age (seconds):", block.timestamp - latestTs);
            console2.log("  -> age (approx hours):", (block.timestamp - latestTs) / 3600);
        }

        (uint256 rTimestamp, uint256 rRefSlot, bytes32 rTreeRoot,) = lazyOracle.latestReportData();
        console2.log("");
        console2.log("latestReportData().timestamp:", rTimestamp);
        console2.log("latestReportData().refSlot:  ", rRefSlot);
        console2.log("latestReportData().treeRoot: ");
        console2.logBytes32(rTreeRoot);

        address vault = vm.envOr("VAULT", address(0));
        if (vault != address(0)) {
            console2.log("");
            console2.log("=== Checking specific vault ===");
            _printVault(vaultHub, vault);
            return;
        }

        uint256 count = vaultHub.vaultsCount();
        console2.log("");
        console2.log("=== Sampling already-connected vaults (no deployment needed) ===");
        console2.log("vaultHub.vaultsCount():", count);

        if (count == 0) {
            console2.log("No vaults currently connected to VaultHub on this network.");
            return;
        }

        uint256 sampleSize = vm.envOr("SAMPLE_SIZE", uint256(5));
        if (sampleSize > count) sampleSize = count;

        // vaultByIndex is 1-indexed (index 0 reverts with ZeroArgument — index 0 is reserved).
        for (uint256 i = 1; i <= sampleSize; i++) {
            address v = vaultHub.vaultByIndex(i);
            console2.log("");
            console2.log("--- vault index", i, "---");
            console2.log("address:", v);
            _printVault(vaultHub, v);
        }
    }

    function _printVault(IVaultHub _vaultHub, address _vault) internal view {
        bool fresh = _vaultHub.isReportFresh(_vault);
        console2.log("isReportFresh:   ", fresh);

        IVaultHub.Report memory r = _vaultHub.latestReport(_vault);
        console2.log("latestReport.totalValue:  ", r.totalValue);
        console2.log("latestReport.inOutDelta:  ", r.inOutDelta);
        console2.log("latestReport.timestamp:   ", r.timestamp);
        if (r.timestamp > 0 && r.timestamp <= block.timestamp) {
            console2.log("latestReport.age (secs):  ", block.timestamp - r.timestamp);
        }
    }
}
