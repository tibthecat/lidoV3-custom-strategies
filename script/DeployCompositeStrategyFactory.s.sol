// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Script} from "forge-std/Script.sol";
import {console} from "forge-std/console.sol";

import {CompositeStrategyFactory} from "src/factories/CompositeStrategyFactory.sol";

/// @notice Deploys CompositeStrategyFactory and records it into the pool-factory deployment JSON
///         alongside the other strategy factories. The composite is child-agnostic — the child
///         factories, weights and per-child deployBytes are handed to it through `strategyDeployBytes`
///         at Factory.createPoolStart time (see docs/composite-deploy.md for the encoding).
///
/// @dev 🚨 GO-LIVE: the deployed CompositeStrategy — AND every child it deploys — ships PAUSED (the
///      composite and LendingRouterStrategy re-pause SUPPLY_FEATURE in initialize(); AaveStrategy is
///      the exception and ships unpaused). NOTHING in src/ grants SUPPLY_RESUME_ROLE, so every
///      `supply` reverts until the pool timelock (DEFAULT_ADMIN_ROLE on the composite and on each
///      child) grants SUPPLY_RESUME_ROLE to a resumer and that resumer calls `resumeSupply()` on the
///      composite and on each still-paused child. The resume step MUST be idempotent (resume-only-if-
///      paused) because AaveStrategy children ship unpaused. Full runbook: docs/composite-deploy.md.
contract DeployCompositeStrategyFactory is Script {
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
        // Carry forward any optional strategy factories already recorded (the composite composes these).
        _carry(existing, "mellowStrategyFactory");
        _carry(existing, "aaveStrategyFactory");
        _carry(existing, "aaveLeverageStrategyFactory");
        _carry(existing, "morphoLeverageStrategyFactory");
        _carry(existing, "lendingRouterStrategyFactory");
        _carry(existing, "symbioticStrategyFactory");

        string memory factories = vm.serializeAddress("factories", "compositeStrategyFactory", _strategyFactory);

        string memory root = vm.serializeString("_root", "deployment", deployment);
        root = vm.serializeString("_root", "factories", factories);

        vm.writeJson(root, _poolFactoryJsonPath);
    }

    function run() external {
        string memory poolFactoryJsonPath =
            vm.envOr("POOL_FACTORY_DEPLOYMENT_JSON", string("deployments/pool-factory-hoodi.json"));

        vm.startBroadcast();
        address strategyFactory = address(new CompositeStrategyFactory());
        vm.stopBroadcast();

        _writePoolFactoryArtifacts(strategyFactory, poolFactoryJsonPath);

        console.log("Deployed CompositeStrategyFactory at", strategyFactory);
        console.log("Updated", poolFactoryJsonPath);
    }
}
