// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/**
 * @title MockWETH
 * @notice WETH9 stand-in: deposit/withdraw wrapping of native ETH, nothing else.
 * @dev AaveLeverageStrategy only calls `withdraw` (via `IWETH`), but tests need `deposit` to seed
 *      the Aave-pool and swap-adapter mocks with WETH liquidity.
 */
contract MockWETH is ERC20 {
    error TransferFailed();

    constructor() ERC20("Wrapped Ether", "WETH") {}

    function deposit() public payable {
        _mint(msg.sender, msg.value);
    }

    function withdraw(uint256 amount) external {
        _burn(msg.sender, amount);
        (bool ok,) = msg.sender.call{value: amount}("");
        if (!ok) revert TransferFailed();
    }

    receive() external payable {
        deposit();
    }
}
