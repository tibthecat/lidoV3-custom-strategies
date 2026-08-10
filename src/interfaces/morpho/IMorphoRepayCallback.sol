// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// @title IMorphoRepayCallback
/// @notice Callback invoked by Morpho's `repay` on msg.sender, AFTER the position's debt is reduced
/// but BEFORE the loan token is pulled from msg.sender, when `data` is non-empty. See IMorpho.repay.
interface IMorphoRepayCallback {
    function onMorphoRepay(uint256 assets, bytes calldata data) external;
}
