// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";

import {MockMorpho} from "test/mocks/MockMorpho.sol";
import {MockMorphoOracle} from "test/mocks/MockMorphoOracle.sol";

/// @notice Broadcasts a MockMorpho singleton + a settable MockMorphoOracle onto a real network as a
///         standing fixture, for networks with no real Morpho Blue market (e.g. Hoodi) to point a
///         MorphoLeverageStrategyFactory at. Mirrors script/DeployAaveMock.s.sol.
///
/// @dev This fixture is enough for the supply-only flow out of the box. To exercise the LEVERAGED
///      flow against it you must additionally: (a) fund the MockMorpho with WETH liquidity (a plain
///      ERC20 transfer to it) so borrow/flashLoan can pay out, and (b) deploy + seed a swap adapter
///      for the unwind leg. The mock does not create markets explicitly — any (loan, collateral,
///      oracle=this, irm, lltv) tuple works, so pass this oracle as MARKET_ORACLE when deploying the
///      factory. Price is ORACLE_PRICE_SCALE (1e36) scaled: collateral value in loan-token terms.
contract DeployMorphoMock is Script {
    function run() external {
        string memory outputJsonPath = _getOutputPath();

        // wstETH ~ 1.15 WETH by default, 1e36-scaled. Override for a different assumed price.
        uint256 oraclePrice = vm.envOr("MORPHO_ORACLE_PRICE", uint256(1.15e36));

        vm.startBroadcast();
        MockMorpho morpho = new MockMorpho();
        MockMorphoOracle oracle = new MockMorphoOracle(oraclePrice);
        vm.stopBroadcast();

        string memory out = vm.serializeAddress("morpho", "morpho", address(morpho));
        out = vm.serializeAddress("morpho", "oracle", address(oracle));
        out = vm.serializeUint("morpho", "oraclePrice", oraclePrice);
        vm.writeJson(out, outputJsonPath);

        console2.log("Morpho mock deployed:");
        console2.log("  morpho:", address(morpho));
        console2.log("  oracle:", address(oracle));
        console2.log("  oraclePrice (1e36):", oraclePrice);
        console2.log("Output written to", outputJsonPath);
    }

    function _getOutputPath() internal view returns (string memory p) {
        try vm.envString("MORPHO_MOCK_DEPLOYED_JSON") returns (string memory provided) {
            if (bytes(provided).length != 0) {
                return provided;
            }
        } catch {}
        string memory network = "local";
        try vm.envString("NETWORK") returns (string memory n) {
            if (bytes(n).length != 0) network = n;
        } catch {}
        return string(abi.encodePacked("deployments/morpho-mock-", network, ".json"));
    }
}
