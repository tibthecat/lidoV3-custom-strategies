// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Script} from "forge-std/Script.sol";
import {console} from "forge-std/console.sol";

import {AaveStrategyFactory} from "src/factories/AaveStrategyFactory.sol";

/// @notice Deploys AaveStrategyFactory pointed at a given Aave v3-shaped pool + aToken (real market or
///         a standing MockAavePool fixture, e.g. one produced by DeployAaveMock.s.sol on Hoodi) and
///         records it into the pool-factory deployment JSON alongside the other strategy factories.
contract DeployAaveStrategyFactory is Script {
    function _writePoolFactoryArtifacts(address _strategyFactory, string memory _poolFactoryJsonPath) internal {
        require(
            vm.isFile(_poolFactoryJsonPath),
            string(abi.encodePacked("POOL_FACTORY_DEPLOYMENT_JSON file does not exist at: ", _poolFactoryJsonPath))
        );

        string memory existing = vm.readFile(_poolFactoryJsonPath);

        string memory deployment = "";
        deployment = vm.serializeAddress("deployment", "factory", vm.parseJsonAddress(existing, "$.deployment.factory"));
        deployment = vm.serializeString("deployment", "network", vm.parseJsonString(existing, "$.deployment.network"));

        string memory factories = "";
        factories = vm.serializeAddress(
            "factories", "stvPoolFactory", vm.parseJsonAddress(existing, "$.factories.stvPoolFactory")
        );
        factories = vm.serializeAddress(
            "factories", "stvStETHPoolFactory", vm.parseJsonAddress(existing, "$.factories.stvStETHPoolFactory")
        );
        factories = vm.serializeAddress(
            "factories", "withdrawalQueueFactory", vm.parseJsonAddress(existing, "$.factories.withdrawalQueueFactory")
        );
        factories = vm.serializeAddress(
            "factories", "distributorFactory", vm.parseJsonAddress(existing, "$.factories.distributorFactory")
        );
        factories = vm.serializeAddress(
            "factories", "timelockFactory", vm.parseJsonAddress(existing, "$.factories.timelockFactory")
        );
        // Carry forward mellowStrategyFactory if it's already present (may not be, on a fresh factory JSON).
        try vm.parseJsonAddress(existing, "$.factories.mellowStrategyFactory") returns (address mellowFactory) {
            if (mellowFactory != address(0)) {
                factories = vm.serializeAddress("factories", "mellowStrategyFactory", mellowFactory);
            }
        } catch {}
        factories = vm.serializeAddress("factories", "aaveStrategyFactory", _strategyFactory);

        string memory root = vm.serializeString("_root", "deployment", deployment);
        root = vm.serializeString("_root", "factories", factories);

        vm.writeJson(root, _poolFactoryJsonPath);
    }

    function run() external {
        string memory poolFactoryJsonPath =
            vm.envOr("POOL_FACTORY_DEPLOYMENT_JSON", string("deployments/pool-factory-hoodi.json"));

        address aavePool = vm.envAddress("AAVE_POOL");
        address aToken = vm.envAddress("A_TOKEN");
        require(aavePool != address(0), "AAVE_POOL must be set");
        require(aToken != address(0), "A_TOKEN must be set");

        vm.startBroadcast();
        address strategyFactory = address(new AaveStrategyFactory(aavePool, aToken));
        vm.stopBroadcast();

        _writePoolFactoryArtifacts(strategyFactory, poolFactoryJsonPath);

        console.log("Deployed AaveStrategyFactory at", strategyFactory);
        console.log("  aavePool:", aavePool);
        console.log("  aToken:", aToken);
        console.log("Updated", poolFactoryJsonPath);
    }
}
