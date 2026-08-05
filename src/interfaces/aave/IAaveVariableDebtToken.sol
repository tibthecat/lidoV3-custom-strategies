// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/**
 * @title IAaveVariableDebtToken
 * @notice Minimal surface of Aave v3's variable debt token.
 * @dev Debt tokens are non-transferable ERC20s; `balanceOf` reflects the borrower's outstanding
 * debt (principal + accrued interest). `approveDelegation` is how a borrower authorizes another
 * address (here, the strategy contract) to open variable-rate debt in the borrower's name via
 * `IAavePool.borrow(..., onBehalfOf: borrower)`.
 */
interface IAaveVariableDebtToken is IERC20 {
    /**
     * @notice Delegates borrowing power of `amount` to `delegatee`, so that `delegatee` can call
     * `IAavePool.borrow` with `onBehalfOf == msg.sender` (the delegator).
     */
    function approveDelegation(address delegatee, uint256 amount) external;

    /**
     * @notice Returns the current delegated borrow allowance `fromUser` has granted to `toUser`.
     */
    function borrowAllowance(address fromUser, address toUser) external view returns (uint256);
}
