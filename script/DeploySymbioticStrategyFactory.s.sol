// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Script} from "forge-std/Script.sol";
import {console} from "forge-std/console.sol";

import {SymbioticStrategyFactory} from "src/factories/SymbioticStrategyFactory.sol";

/// @notice Deploys SymbioticStrategyFactory pinned to a Symbiotic **Core V1** collateral vault and
///         records it into the pool-factory deployment JSON alongside the other strategy factories.
///
/// @dev The factory is pinned to one curated vault (a factory instance per vault; point at a different
///      vault by deploying another factory). The vault address comes from a params JSON — see
///      config/mainnet-symbiotic.json, which ships as a template with a zero-address placeholder that
///      MUST be replaced with the chosen curated wstETH vault before a real deploy. The strategy's own
///      constructor asserts `vault.collateral() == pool.WSTETH()` at Factory.createPoolFinish time, so
///      a wrong-collateral vault fails loudly there; this script only guards against a zero placeholder.
///
/// @dev 🚨 GO-LIVE: the deployed SymbioticStrategy ships PAUSED. `initialize()` leaves SUPPLY_FEATURE
///      paused on the proxy and NOTHING in src/ grants SUPPLY_RESUME_ROLE — so every `supply` reverts
///      until the pool timelock (DEFAULT_ADMIN_ROLE) grants SUPPLY_RESUME_ROLE to a resumer and that
///      resumer calls `resumeSupply()`. The exit path (WITHDRAW_FEATURE) ships UNPAUSED so existing
///      positions can always be unwound.
contract DeploySymbioticStrategyFactory is Script {
    function _carry(string memory existing, string memory key) internal returns (bool) {
        try vm.parseJsonAddress(existing, string(abi.encodePacked("$.factories.", key))) returns (address a) {
            if (a != address(0)) {
                vm.serializeAddress("factories", key, a);
                return true;
            }
        } catch {}
        return false;
    }

    function _writePoolFactoryArtifacts(address _strategyFactory, string memory _poolFactoryJsonPath) internal {
        require(
            vm.isFile(_poolFactoryJsonPath),
            string(abi.encodePacked("POOL_FACTORY_DEPLOYMENT_JSON file does not exist at: ", _poolFactoryJsonPath))
        );

        string memory existing = vm.readFile(_poolFactoryJsonPath);

        string memory deployment = "";
        deployment = vm.serializeAddress("deployment", "factory", vm.parseJsonAddress(existing, "$.deployment.factory"));
        deployment = vm.serializeString("deployment", "network", vm.parseJsonString(existing, "$.deployment.network"));

        // Required core factory keys.
        vm.serializeAddress("factories", "stvPoolFactory", vm.parseJsonAddress(existing, "$.factories.stvPoolFactory"));
        vm.serializeAddress(
            "factories", "stvStETHPoolFactory", vm.parseJsonAddress(existing, "$.factories.stvStETHPoolFactory")
        );
        vm.serializeAddress(
            "factories", "withdrawalQueueFactory", vm.parseJsonAddress(existing, "$.factories.withdrawalQueueFactory")
        );
        vm.serializeAddress(
            "factories", "distributorFactory", vm.parseJsonAddress(existing, "$.factories.distributorFactory")
        );
        vm.serializeAddress(
            "factories", "timelockFactory", vm.parseJsonAddress(existing, "$.factories.timelockFactory")
        );
        // Carry forward any optional strategy factories already recorded.
        _carry(existing, "mellowStrategyFactory");
        _carry(existing, "aaveStrategyFactory");
        _carry(existing, "aaveLeverageStrategyFactory");
        _carry(existing, "morphoLeverageStrategyFactory");
        _carry(existing, "lendingRouterStrategyFactory");

        string memory factories = vm.serializeAddress("factories", "symbioticStrategyFactory", _strategyFactory);

        string memory root = vm.serializeString("_root", "deployment", deployment);
        root = vm.serializeString("_root", "factories", factories);

        vm.writeJson(root, _poolFactoryJsonPath);
    }

    function run() external {
        string memory poolFactoryJsonPath =
            vm.envOr("POOL_FACTORY_DEPLOYMENT_JSON", string("deployments/pool-factory-hoodi.json"));
        string memory symbioticParamsJsonPath = vm.envString("SYMBIOTIC_POOL_PARAMS_JSON");
        require(
            bytes(symbioticParamsJsonPath).length != 0, "SYMBIOTIC_POOL_PARAMS_JSON env var must be set and non-empty"
        );
        require(
            vm.isFile(symbioticParamsJsonPath),
            string(abi.encodePacked("SYMBIOTIC_POOL_PARAMS_JSON file does not exist at: ", symbioticParamsJsonPath))
        );

        string memory json = vm.readFile(symbioticParamsJsonPath);
        address vault = vm.parseJsonAddress(json, "$.symbiotic.vault");
        require(vault != address(0), "symbiotic.vault must be set (config ships with a zero placeholder)");

        vm.startBroadcast();
        address strategyFactory = address(new SymbioticStrategyFactory(vault));
        vm.stopBroadcast();

        _writePoolFactoryArtifacts(strategyFactory, poolFactoryJsonPath);

        console.log("Deployed SymbioticStrategyFactory at", strategyFactory);
        console.log("  vault:", vault);
        console.log("Updated", poolFactoryJsonPath);
    }
}
