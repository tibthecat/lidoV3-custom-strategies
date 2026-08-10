// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// @title IMorphoFlashLoanCallback
/// @notice Callback invoked by Morpho's `flashLoan` on msg.sender after the tokens are transferred
/// out and before they are pulled back. Part of the IMorpho surface; MorphoLeverageStrategy unwinds
/// via the repay callback instead, so it does not implement this.
interface IMorphoFlashLoanCallback {
    function onMorphoFlashLoan(uint256 assets, bytes calldata data) external;
}
