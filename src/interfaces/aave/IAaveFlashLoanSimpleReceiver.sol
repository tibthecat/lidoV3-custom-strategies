// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/**
 * @title IAaveFlashLoanSimpleReceiver
 * @notice Callback interface Aave's Pool invokes on `flashLoanSimple`.
 */
interface IAaveFlashLoanSimpleReceiver {
    /**
     * @notice Executes an operation after receiving the flash-loaned amount.
     * @dev Must approve `asset` for `amount + premium` back to `msg.sender` (the Pool) before returning.
     * @param asset The flash-borrowed asset.
     * @param amount The amount flash-borrowed.
     * @param premium The fee owed on top of `amount`.
     * @param initiator The address that initiated the flash loan (must be checked by the receiver).
     * @param params Arbitrary data forwarded from the `flashLoanSimple` call.
     * @return True if the operation succeeded and the Pool may pull back amount + premium.
     */
    function executeOperation(address asset, uint256 amount, uint256 premium, address initiator, bytes calldata params)
        external
        returns (bool);
}
