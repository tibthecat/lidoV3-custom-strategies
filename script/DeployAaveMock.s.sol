// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";

import {MockAavePool} from "src/mock/aave/MockAavePool.sol";

/// @notice Broadcasts MockAavePool (+ its MockAToken) onto a real network as a standing fixture,
///         for networks with no real Aave v3 market (e.g. Hoodi) to point AaveStrategyFactory at.
contract DeployAaveMock is Script {
    function run() external {
        string memory outputJsonPath = _getOutputPath();

        address wsteth = vm.envOr("WSTETH", address(0));
        require(wsteth != address(0), "WSTETH must be set");

        vm.startBroadcast();
        MockAavePool pool = new MockAavePool(wsteth);
        vm.stopBroadcast();

        address aToken = address(pool.A_TOKEN());

        string memory out = vm.serializeAddress("aave", "pool", address(pool));
        out = vm.serializeAddress("aave", "aToken", aToken);
        vm.writeJson(out, outputJsonPath);

        console2.log("Aave mock deployed:");
        console2.log("  pool:", address(pool));
        console2.log("  aToken:", aToken);
        console2.log("Output written to", outputJsonPath);
    }

    function _getOutputPath() internal view returns (string memory p) {
        // Prefer env var if provided, fallback to deployments/aave-mock-<network>.json
        try vm.envString("AAVE_MOCK_DEPLOYED_JSON") returns (string memory provided) {
            if (bytes(provided).length != 0) {
                return provided;
            }
        } catch {}
        string memory network = "local";
        try vm.envString("NETWORK") returns (string memory n) {
            if (bytes(n).length != 0) network = n;
        } catch {}
        return string(abi.encodePacked("deployments/aave-mock-", network, ".json"));
    }
}
