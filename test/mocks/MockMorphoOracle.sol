// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IMorphoOracle} from "src/interfaces/morpho/IMorphoOracle.sol";

/// @notice Settable Morpho oracle stand-in. `price()` returns the collateral price quoted in
/// loan-token terms scaled by Morpho's ORACLE_PRICE_SCALE (1e36). Both MockMorpho's health checks
/// and the strategy's UI-only healthFactorOf read it, so setting it moves post-condition edges.
contract MockMorphoOracle is IMorphoOracle {
    uint256 public price;

    constructor(uint256 price_) {
        price = price_;
    }

    function setPrice(uint256 price_) external {
        price = price_;
    }
}
