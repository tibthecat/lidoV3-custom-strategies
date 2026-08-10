// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// @title IMorphoSupplyCollateralCallback
/// @notice Callback invoked by Morpho's `supplyCollateral` on msg.sender, BEFORE the collateral is
/// pulled from msg.sender, when `data` is non-empty. See IMorpho.supplyCollateral.
interface IMorphoSupplyCollateralCallback {
    function onMorphoSupplyCollateral(uint256 assets, bytes calldata data) external;
}
