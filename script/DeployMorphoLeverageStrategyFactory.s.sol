// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Script} from "forge-std/Script.sol";
import {console} from "forge-std/console.sol";

import {MorphoLeverageStrategyFactory} from "src/factories/MorphoLeverageStrategyFactory.sol";

/// @notice Deploys MorphoLeverageStrategyFactory pinned to a single immutable Morpho Blue market
///         (real market or a standing MockMorpho fixture) plus a WETH/wstETH swap adapter, and
///         records it into the pool-factory deployment JSON alongside the other strategy factories.
///         Mirrors DeployAaveLeverageStrategyFactory.
///
/// @dev Unlike Aave, ALL market-level parameters live on the factory (a Morpho market is an immutable
///      (loan, collateral, oracle, irm, lltv) tuple, and the health-factor floor is advisory), so the
///      per-pool `deployBytes` is just `abi.encode(bool allowListEnabled)`. If a better market
///      launches, redeploy the factory — there is deliberately no admin-settable market.
contract DeployMorphoLeverageStrategyFactory is Script {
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
        // Carry forward the other optional strategy factories if already present.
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
        try vm.parseJsonAddress(existing, "$.factories.aaveLeverageStrategyFactory") returns (address aaveLevFactory) {
            if (aaveLevFactory != address(0)) {
                factories = vm.serializeAddress("factories", "aaveLeverageStrategyFactory", aaveLevFactory);
            }
        } catch {}
        factories = vm.serializeAddress("factories", "morphoLeverageStrategyFactory", _strategyFactory);

        string memory root = vm.serializeString("_root", "deployment", deployment);
        root = vm.serializeString("_root", "factories", factories);

        vm.writeJson(root, _poolFactoryJsonPath);
    }

    function run() external {
        string memory poolFactoryJsonPath =
            vm.envOr("POOL_FACTORY_DEPLOYMENT_JSON", string("deployments/pool-factory-hoodi.json"));

        address morpho = vm.envAddress("MORPHO");
        address weth = vm.envAddress("WETH");
        address swapAdapter = vm.envAddress("SWAP_ADAPTER");
        uint256 minHealthFactorWad = vm.envUint("MIN_HEALTH_FACTOR_WAD");
        // The market tuple. loan/collateral must be WETH/wstETH; oracle/irm/lltv define which market.
        address marketLoanToken = vm.envAddress("MARKET_LOAN_TOKEN");
        address marketCollateralToken = vm.envAddress("MARKET_COLLATERAL_TOKEN");
        address marketOracle = vm.envAddress("MARKET_ORACLE");
        address marketIrm = vm.envAddress("MARKET_IRM");
        uint256 marketLltv = vm.envUint("MARKET_LLTV");

        require(morpho != address(0), "MORPHO must be set");
        require(weth != address(0), "WETH must be set");
        require(swapAdapter != address(0), "SWAP_ADAPTER must be set");
        require(minHealthFactorWad > 1e18, "MIN_HEALTH_FACTOR_WAD must exceed 1e18");
        require(marketOracle != address(0), "MARKET_ORACLE must be set");
        require(marketIrm != address(0), "MARKET_IRM must be set");
        require(marketLltv != 0, "MARKET_LLTV must be set");

        vm.startBroadcast();
        address strategyFactory = address(
            new MorphoLeverageStrategyFactory(
                MorphoLeverageStrategyFactory.FactoryConfig({
                    morpho: morpho,
                    weth: weth,
                    swapAdapter: swapAdapter,
                    minHealthFactorWad: minHealthFactorWad,
                    marketLoanToken: marketLoanToken,
                    marketCollateralToken: marketCollateralToken,
                    marketOracle: marketOracle,
                    marketIrm: marketIrm,
                    marketLltv: marketLltv
                })
            )
        );
        vm.stopBroadcast();

        _writePoolFactoryArtifacts(strategyFactory, poolFactoryJsonPath);

        console.log("Deployed MorphoLeverageStrategyFactory at", strategyFactory);
        console.log("  morpho:", morpho);
        console.log("  weth:", weth);
        console.log("  swapAdapter:", swapAdapter);
        console.log("  marketOracle:", marketOracle);
        console.log("  marketIrm:", marketIrm);
        console.log("  marketLltv:", marketLltv);
        console.log("Updated", poolFactoryJsonPath);
    }
}
