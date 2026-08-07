// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";

import {ILazyOracle} from "src/interfaces/core/ILazyOracle.sol";
import {ILidoLocator} from "src/interfaces/core/ILidoLocator.sol";

/**
 * @title UpdateVaultData
 * @notice Freshens a specific vault's on-chain report by submitting a Merkle proof extracted from
 *         the oracle's latest published report. `LazyOracle.updateVaultData` is permissionless —
 *         anyone holding a valid proof for the current report root may submit it, for any vault
 *         included in that report (see the Phase 0.2 investigation notes: the report tree covers
 *         essentially every connected vault every cycle, but per-vault on-chain freshness only
 *         advances when *someone* actually submits this call — on Hoodi, almost nobody does).
 * @dev The report is an OpenZeppelin `@openzeppelin/merkle-tree` "standard-v1" JSON export,
 *      published to IPFS at the CID returned by `ILazyOracle.latestReportData()` (see
 *      CheckReportFreshness.s.sol, which logs this CID). Its `tree` array is a heap-indexed
 *      complete binary tree (root at index 0; node i's children are 2i+1/2i+2), so a leaf-to-root
 *      proof is just: sibling(i) = i-1 if i is even, i+1 if i is odd; parent(i) = (i-1)/2. No
 *      external tooling needed to derive proofs — it's pure array indexing, hence a Foundry script
 *      instead of a JS helper.
 *
 * Usage:
 *   1. Download the current report JSON (CID from CheckReportFreshness.s.sol's
 *      `latestReportData().treeRoot`/CID log, or read live: `cast call <LAZY_ORACLE>
 *      "latestReportData()(uint256,uint256,bytes32,string)" --rpc-url <RPC_URL>`):
 *        curl -sL "https://ipfs.io/ipfs/<CID>" -o artifacts/hoodi-report.json
 *
 *   2. Dry run first (no --broadcast) to sanity check without spending gas:
 *        CORE_LOCATOR_ADDRESS=0xe2EF9536DAAAEBFf5b1c130957AB3E80056b06D8 \
 *        VAULT=0x... \
 *        REPORT_JSON_PATH=artifacts/hoodi-report.json \
 *          forge script script/UpdateVaultData.s.sol:UpdateVaultData --rpc-url https://hoodi.drpc.org
 *
 *   3. Then for real, add --broadcast --private-key $PRIVATE_KEY (or --account/--ledger).
 *
 * Required env vars:
 *   CORE_LOCATOR_ADDRESS - Lido Locator address
 *   VAULT                - vault address to freshen
 *   REPORT_JSON_PATH      - local path to the downloaded report JSON (step 1 above)
 */
contract UpdateVaultData is Script {
    function run() external {
        address locatorAddress = vm.envAddress("CORE_LOCATOR_ADDRESS");
        address vault = vm.envAddress("VAULT");
        string memory jsonPath = vm.envString("REPORT_JSON_PATH");

        ILidoLocator locator = ILidoLocator(locatorAddress);
        ILazyOracle lazyOracle = ILazyOracle(locator.lazyOracle());

        require(vm.isFile(jsonPath), string.concat("REPORT_JSON_PATH file does not exist at: ", jsonPath));
        string memory json = vm.readFile(jsonPath);

        bytes32[] memory tree = vm.parseJsonBytes32Array(json, "$.tree");
        require(tree.length > 0, "empty tree in report JSON");

        // Safety check: the downloaded report's root must match the currently on-chain root, or
        // the proof we build won't verify against it (or, worse, would verify against a root
        // that's since been superseded by a newer report - always use the freshest download).
        (,, bytes32 onChainRoot,) = lazyOracle.latestReportData();
        require(
            tree[0] == onChainRoot,
            "report JSON root does not match on-chain latestReportData().treeRoot - re-download the current report"
        );

        (
            uint256 treeIndex,
            uint256 totalValue,
            uint256 cumulativeLidoFees,
            uint256 liabilityShares,
            uint256 maxLiabilityShares,
            uint256 slashingReserve,
            bool found
        ) = _findVault(json, vault);
        require(found, "vault not present in this report's tree");

        bytes32 leaf = keccak256(
            bytes.concat(
                keccak256(
                    abi.encode(vault, totalValue, cumulativeLidoFees, liabilityShares, maxLiabilityShares, slashingReserve)
                )
            )
        );
        require(tree[treeIndex] == leaf, "recomputed leaf hash does not match tree entry at treeIndex");

        bytes32[] memory proof = _getProof(tree, treeIndex);

        console2.log("vault:              ", vault);
        console2.log("treeIndex:          ", treeIndex);
        console2.log("totalValue:         ", totalValue);
        console2.log("cumulativeLidoFees: ", cumulativeLidoFees);
        console2.log("liabilityShares:    ", liabilityShares);
        console2.log("maxLiabilityShares: ", maxLiabilityShares);
        console2.log("slashingReserve:    ", slashingReserve);
        console2.log("proof length:       ", proof.length);

        vm.startBroadcast();
        lazyOracle.updateVaultData(
            vault, totalValue, cumulativeLidoFees, liabilityShares, maxLiabilityShares, slashingReserve, proof
        );
        vm.stopBroadcast();

        console2.log("updateVaultData submitted for", vault);
    }

    /// @dev Linear scan over `.values[i]` until an out-of-range index causes vm.parseJsonAddress
    ///      to revert (caught to mean "end of array"). O(n) cheatcode calls, but this only runs
    ///      once locally per script invocation — not on-chain, no gas cost.
    function _findVault(string memory json, address vault)
        internal
        pure
        returns (
            uint256 treeIndex,
            uint256 totalValue,
            uint256 cumulativeLidoFees,
            uint256 liabilityShares,
            uint256 maxLiabilityShares,
            uint256 slashingReserve,
            bool found
        )
    {
        for (uint256 i = 0;; i++) {
            string memory base = string.concat("$.values[", vm.toString(i), "]");

            address addr;
            try vm.parseJsonAddress(json, string.concat(base, ".value[0]")) returns (address a) {
                addr = a;
            } catch {
                return (0, 0, 0, 0, 0, 0, false); // reached end of values array
            }

            if (addr == vault) {
                treeIndex = vm.parseJsonUint(json, string.concat(base, ".treeIndex"));
                totalValue = vm.parseJsonUint(json, string.concat(base, ".value[1]"));
                cumulativeLidoFees = vm.parseJsonUint(json, string.concat(base, ".value[2]"));
                liabilityShares = vm.parseJsonUint(json, string.concat(base, ".value[3]"));
                maxLiabilityShares = vm.parseJsonUint(json, string.concat(base, ".value[4]"));
                slashingReserve = vm.parseJsonUint(json, string.concat(base, ".value[5]"));
                return (treeIndex, totalValue, cumulativeLidoFees, liabilityShares, maxLiabilityShares, slashingReserve, true);
            }
        }
    }

    /// @dev OpenZeppelin StandardMerkleTree layout: heap-indexed complete binary tree, root at 0,
    ///      node i's children at 2i+1/2i+2. Leaf-to-root proof: repeatedly take the sibling
    ///      (i-1 if i even, i+1 if i odd) then move to the parent ((i-1)/2), until reaching root.
    function _getProof(bytes32[] memory tree, uint256 leafIndex) internal pure returns (bytes32[] memory proof) {
        uint256 count = 0;
        uint256 idx = leafIndex;
        while (idx > 0) {
            idx = (idx - 1) / 2;
            count++;
        }

        proof = new bytes32[](count);
        idx = leafIndex;
        for (uint256 i = 0; i < count; i++) {
            uint256 sibling = idx % 2 == 0 ? idx - 1 : idx + 1;
            require(sibling < tree.length, "sibling index out of bounds - malformed tree?");
            proof[i] = tree[sibling];
            idx = (idx - 1) / 2;
        }
    }
}
