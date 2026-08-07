// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/**
 * @title ISwapAdapter
 * @notice Minimal, DEX-agnostic swap surface the leverage strategy calls to convert between the
 * borrow asset (WETH) and the collateral asset (wstETH) while unwinding a loop.
 * @dev Deliberately not tied to a specific router (Uniswap/Curve/1inch/CoW/etc.). A concrete
 * adapter contract implementing this interface — e.g. a thin wrapper around a Uniswap v3
 * single-hop swap or a 0x/1inch aggregator call — is expected to be deployed and wired in per
 * environment (mainnet vs. Hoodi have different available liquidity). Whoever wires this up is
 * responsible for slippage/MEV protection appropriate to that venue; this interface only fixes
 * the shape the strategy depends on.
 */
interface ISwapAdapter {
    /**
     * @notice Swaps exactly `amountIn` of `tokenIn` for `tokenOut`, sending output to `recipient`.
     * @dev Caller (the strategy, via its own balance during the flash-loan callback) must have
     * approved this adapter for `amountIn` beforehand.
     * @param minAmountOut Slippage floor; the adapter must revert if it cannot meet this.
     * @return amountOut The actual amount of `tokenOut` delivered to `recipient`.
     */
    function swapExactInput(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut,
        address recipient
    ) external returns (uint256 amountOut);
}
