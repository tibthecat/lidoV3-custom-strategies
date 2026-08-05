// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @notice Minimal aToken stand-in: 1:1 mint/burn, no interest accrual. mint/burn restricted to
///         the MockAavePool that deployed it.
contract MockAToken is ERC20 {
    address public immutable POOL;

    error OnlyPool();

    constructor(address pool_) ERC20("Mock Aave wstETH", "aWSTETH-mock") {
        POOL = pool_;
    }

    function mint(address to, uint256 amount) external {
        if (msg.sender != POOL) revert OnlyPool();
        _mint(to, amount);
    }

    function burn(address from, uint256 amount) external {
        if (msg.sender != POOL) revert OnlyPool();
        _burn(from, amount);
    }
}
