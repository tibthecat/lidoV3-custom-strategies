// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Script} from "forge-std/Script.sol";
import {console} from "forge-std/console.sol";

import {AaveLeverageStrategyFactory} from "src/factories/AaveLeverageStrategyFactory.sol";

/// @notice Deploys AaveLeverageStrategyFactory pointed at a given Aave v3-shaped market (real market or
///         a standing MockAaveLeveragePool fixture) plus a WETH/wstETH swap adapter, and records it into
///         the pool-factory deployment JSON alongside the other strategy factories. The leverage factory
///         carries five market-level immutables the plain Aave factory does not — the WETH reserve, its
///         variable-debt token, the swap adapter, and the E-Mode category the correlated-asset loop needs
///         — so those are read from env here rather than from per-deployment `deployBytes`.
contract DeployAaveLeverageStrategyFactory is Script {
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
        // Carry forward the other optional strategy factories if already present (any of them may be
        // absent on a fresh factory JSON, hence the try/catch).
        try vm.parseJsonAddress(existing, "$.factories.mellowStrategyFactory") returns (address mellowFactory) {
            if (mellowFactory != address(0)) {
                factories = vm.serializeAddress("factories", "mellowStrategyFactory", mellowFactory);
            }
        } catch {}
        try vm.parseJsonAddress(existing, "$.factories.aaveStrategyFactory") returns (address aaveFactory) {
            if (aaveFactory != address(0)) {
                factories = vm.serializeAddress("factories", "aaveStrategyFactory", aaveFactory);
            }
        } catch {}
        factories = vm.serializeAddress("factories", "aaveLeverageStrategyFactory", _strategyFactory);

        string memory root = vm.serializeString("_root", "deployment", deployment);
        root = vm.serializeString("_root", "factories", factories);

        vm.writeJson(root, _poolFactoryJsonPath);
    }

    function run() external {
        string memory poolFactoryJsonPath =
            vm.envOr("POOL_FACTORY_DEPLOYMENT_JSON", string("deployments/pool-factory-hoodi.json"));

        address aavePool = vm.envAddress("AAVE_POOL");
        address aToken = vm.envAddress("A_TOKEN");
        address weth = vm.envAddress("WETH");
        address debtWeth = vm.envAddress("DEBT_WETH");
        address swapAdapter = vm.envAddress("SWAP_ADAPTER");
        // A property of the target market, not the pool: Core and Prime number their E-Mode
        // categories independently. Defaults to 1 (the ETH-correlated category on most markets);
        // set to 0 to deploy with E-Mode disabled.
        uint8 eModeCategoryId = uint8(vm.envOr("AAVE_EMODE_CATEGORY_ID", uint256(1)));

        require(aavePool != address(0), "AAVE_POOL must be set");
        require(aToken != address(0), "A_TOKEN must be set");
        require(weth != address(0), "WETH must be set");
        require(debtWeth != address(0), "DEBT_WETH must be set");
        require(swapAdapter != address(0), "SWAP_ADAPTER must be set");

        vm.startBroadcast();
        address strategyFactory =
            address(new AaveLeverageStrategyFactory(aavePool, aToken, weth, debtWeth, swapAdapter, eModeCategoryId));
        vm.stopBroadcast();

        _writePoolFactoryArtifacts(strategyFactory, poolFactoryJsonPath);

        console.log("Deployed AaveLeverageStrategyFactory at", strategyFactory);
        console.log("  aavePool:", aavePool);
        console.log("  aToken:", aToken);
        console.log("  weth:", weth);
        console.log("  debtWeth:", debtWeth);
        console.log("  swapAdapter:", swapAdapter);
        console.log("  eModeCategoryId:", eModeCategoryId);
        console.log("Updated", poolFactoryJsonPath);
    }
}
