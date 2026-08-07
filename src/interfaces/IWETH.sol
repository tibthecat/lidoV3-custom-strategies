// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/**
 * @title IWETH
 * @notice Minimal WETH9 surface: just the unwrap function AaveLeverageStrategy needs to convert
 * flash-borrowed WETH into native ETH before staking it via the pool's depositETH(). Deliberately
 * narrow — this is not a general WETH interface, only what this strategy calls.
 */
interface IWETH {
    /// @notice Burns `amount` of the caller's WETH and sends that much native ETH back to the caller.
    function withdraw(uint256 amount) external;
}
