// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/**
 * @title MockVariableDebtToken
 * @notice Bare-bones variable debt token stand-in: 1:1 mint/burn against borrowed/repaid amounts,
 * restricted to the owning pool mock, plus `approveDelegation` credit-delegation bookkeeping so
 * AaveLeverageStrategy's borrow-on-behalf-of-forwarder flow can be exercised. No interest
 * accrual — same mechanics-fixture philosophy as MockAToken.
 * @dev Real Aave debt tokens block transfer()/transferFrom() entirely (debt isn't transferable
 * between users); this mock does not override _update to block transfers since nothing in the
 * strategy or its tests calls them, but callers should not rely on transferability.
 */
contract MockVariableDebtToken is ERC20 {
    address public immutable POOL;

    mapping(address fromUser => mapping(address toUser => uint256 amount)) internal _borrowAllowance;

    error OnlyPool();
    error InsufficientDelegation(uint256 available, uint256 requested);

    constructor(address pool_, string memory name_, string memory symbol_) ERC20(name_, symbol_) {
        POOL = pool_;
    }

    modifier onlyPool() {
        if (msg.sender != POOL) revert OnlyPool();
        _;
    }

    function approveDelegation(address delegatee, uint256 amount) external {
        _borrowAllowance[msg.sender][delegatee] = amount;
    }

    function borrowAllowance(address fromUser, address toUser) external view returns (uint256) {
        return _borrowAllowance[fromUser][toUser];
    }

    /// @notice Called by the pool mock when `caller != onBehalfOf` to spend down delegation.
    function poolSpendDelegation(address fromUser, address toUser, uint256 amount) external onlyPool {
        if (fromUser == toUser) return;
        uint256 available = _borrowAllowance[fromUser][toUser];
        if (available < amount) revert InsufficientDelegation(available, amount);
        if (available != type(uint256).max) {
            _borrowAllowance[fromUser][toUser] = available - amount;
        }
    }

    function mint(address to, uint256 amount) external onlyPool {
        _mint(to, amount);
    }

    function burn(address from, uint256 amount) external onlyPool {
        _burn(from, amount);
    }
}
