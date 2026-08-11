// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Script} from "forge-std/Script.sol";
import {console} from "forge-std/console.sol";

import {MarketParams} from "src/interfaces/morpho/IMorpho.sol";
import {AaveVenueAdapter} from "src/strategy/adapters/AaveVenueAdapter.sol";
import {MorphoVenueAdapter} from "src/strategy/adapters/MorphoVenueAdapter.sol";

/**
 * @notice Deploys the two launch venue adapters for LendingRouterStrategy (Aave v3 + Morpho Blue)
 *         and writes their addresses to a JSON. These addresses are then passed, in venue-id order,
 *         as the `initialAdapters` array inside `strategyDeployBytes`
 *         (`abi.encode(bool allowListEnabled, address[] initialAdapters, uint16 defaultVenueId)`)
 *         when calling Factory.createPoolStart/createPoolFinish.
 *
 * @dev On Hoodi (no real Aave/Morpho markets) point AAVE_POOL/A_TOKEN at a MockAavePool fixture
 *      (DeployAaveMock.s.sol) and MORPHO at a MockMorpho fixture (DeployMorphoMock.s.sol). The Morpho
 *      market is supplied as its five components; wstETH must be the loan token.
 */
contract DeployLendingRouterAdapters is Script {
    function run() external {
        address wsteth = vm.envAddress("WSTETH");
        address aavePool = vm.envAddress("AAVE_POOL");
        address aToken = vm.envAddress("A_TOKEN");
        address morpho = vm.envAddress("MORPHO");

        // Morpho market components. loanToken must equal WSTETH (validated in the adapter ctor).
        MarketParams memory market = MarketParams({
            loanToken: wsteth,
            collateralToken: vm.envAddress("MORPHO_COLLATERAL_TOKEN"),
            oracle: vm.envAddress("MORPHO_ORACLE"),
            irm: vm.envAddress("MORPHO_IRM"),
            lltv: vm.envUint("MORPHO_LLTV")
        });

        vm.startBroadcast();
        AaveVenueAdapter aaveAdapter = new AaveVenueAdapter(wsteth, aavePool, aToken);
        MorphoVenueAdapter morphoAdapter = new MorphoVenueAdapter(wsteth, morpho, market);
        vm.stopBroadcast();

        string memory outputJsonPath =
            vm.envOr("LENDING_ROUTER_ADAPTERS_JSON", string("deployments/lending-router-adapters-hoodi.json"));

        // Venue id order: 0 = Aave, 1 = Morpho.
        string memory out = vm.serializeAddress("adapters", "aaveVenueAdapter", address(aaveAdapter));
        out = vm.serializeAddress("adapters", "morphoVenueAdapter", address(morphoAdapter));
        vm.writeJson(out, outputJsonPath);

        console.log("Deployed LendingRouter venue adapters:");
        console.log("  venue 0 (Aave):  ", address(aaveAdapter));
        console.log("  venue 1 (Morpho):", address(morphoAdapter));
        console.log("Output written to", outputJsonPath);
    }
}
