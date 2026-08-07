// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {ISwapAdapter} from "src/interfaces/ISwapAdapter.sol";

/**
 * @title MockSwapAdapter
 * @notice Test-only ISwapAdapter implementation: swaps WETH<->wstETH at a fixed configured rate
 * out of pre-funded liquidity, with a flat fee. There is deliberately no real AMM curve, price
 * impact, or external liquidity here — this only exists to exercise AaveLeverageStrategy's call
 * sequencing (approve -> swap -> use output) against something that behaves like a router, not
 * to model real DEX execution. A real deployment must wire in an actual Uniswap v3 / aggregator
 * adapter with genuine slippage and MEV protection.
 */
contract MockSwapAdapter is ISwapAdapter {
    using SafeERC20 for IERC20;

    error UnsupportedPair(address tokenIn, address tokenOut);
    error SlippageExceeded(uint256 amountOut, uint256 minAmountOut);
    error InsufficientAdapterLiquidity(address token, uint256 available, uint256 requested);

    IERC20 public immutable WETH;
    IERC20 public immutable WSTETH;

    /// @dev 1e27 fixed point (ray): amount of WETH per 1 wstETH.
    uint256 public immutable WSTETH_PRICE_IN_WETH_RAY;

    /// @dev bps taken out of every swap's output, simulating a nonzero real-world swap cost so
    /// the strategy's buffer/slippage-floor logic actually gets exercised in tests.
    uint256 public constant FEE_BPS = 10; // 0.10%

    constructor(address weth_, address wsteth_, uint256 wstethPriceInWethRay_) {
        WETH = IERC20(weth_);
        WSTETH = IERC20(wsteth_);
        WSTETH_PRICE_IN_WETH_RAY = wstethPriceInWethRay_;
    }

    function swapExactInput(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut,
        address recipient
    ) external returns (uint256 amountOut) {
        IERC20 tin = IERC20(tokenIn);
        IERC20 tout = IERC20(tokenOut);

        uint256 grossOut;
        if (tokenIn == address(WETH) && tokenOut == address(WSTETH)) {
            grossOut = (amountIn * 1e27) / WSTETH_PRICE_IN_WETH_RAY;
        } else if (tokenIn == address(WSTETH) && tokenOut == address(WETH)) {
            grossOut = (amountIn * WSTETH_PRICE_IN_WETH_RAY) / 1e27;
        } else {
            revert UnsupportedPair(tokenIn, tokenOut);
        }

        amountOut = grossOut - (grossOut * FEE_BPS) / 10_000;
        if (amountOut < minAmountOut) revert SlippageExceeded(amountOut, minAmountOut);

        uint256 available = tout.balanceOf(address(this));
        if (available < amountOut) revert InsufficientAdapterLiquidity(tokenOut, available, amountOut);

        tin.safeTransferFrom(msg.sender, address(this), amountIn);
        tout.safeTransfer(recipient, amountOut);
    }

    /// @notice Test/deploy helper: funds this adapter with liquidity for one side of the pair.
    function seedLiquidity(address token, uint256 amount) external {
        IERC20(token).safeTransferFrom(msg.sender, address(this), amount);
    }
}
