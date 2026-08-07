// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @notice Minimal aToken stand-in: 1:1 mint/burn, no interest accrual. mint/burn restricted to
///         the pool mock that deployed it.
contract MockAToken is ERC20 {
    address public immutable POOL;

    error OnlyPool();

    constructor(address pool_, string memory name_, string memory symbol_) ERC20(name_, symbol_) {
        POOL = pool_;
    }

    modifier onlyPool() {
        if (msg.sender != POOL) revert OnlyPool();
        _;
    }

    function mint(address to, uint256 amount) external onlyPool {
        _mint(to, amount);
    }

    function burn(address from, uint256 amount) external onlyPool {
        _burn(from, amount);
    }
}
