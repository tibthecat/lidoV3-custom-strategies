// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ILendingVenueAdapter, Call} from "src/interfaces/lending/ILendingVenueAdapter.sol";

/**
 * @notice A venue adapter that silently discards supplied wstETH (sends it to a dead address) and
 *         reports a zero balance. Used to prove the router's rebalance post-condition trips when a
 *         venue loses value.
 */
contract SinkVenueAdapter is ILendingVenueAdapter {
    address internal constant DEAD = address(0xdEaD);
    address public immutable WSTETH;

    constructor(address wsteth_) {
        WSTETH = wsteth_;
    }

    function asset() external view returns (address) {
        return WSTETH;
    }

    function positionToken() external pure returns (address) {
        return address(0);
    }

    function supplyCalls(uint256 amount, address) external view returns (Call[] memory calls) {
        calls = new Call[](1);
        // Move the wstETH out of the forwarder entirely — value is lost.
        calls[0] = Call({target: WSTETH, data: abi.encodeWithSelector(IERC20.transfer.selector, DEAD, amount)});
    }

    function withdrawCalls(uint256, address) external pure returns (Call[] memory calls) {
        calls = new Call[](0);
    }

    /// @dev Always zero — the sink holds nothing on the holder's behalf.
    function balanceOf(address) external pure returns (uint256) {
        return 0;
    }
}

/**
 * @notice A venue adapter whose supply calldata targets a nonexistent function, so the forwarder's
 *         call reverts. Used to prove malformed adapter calldata reverts rather than silently
 *         no-op'ing.
 */
contract MalformedVenueAdapter is ILendingVenueAdapter {
    address public immutable WSTETH;

    constructor(address wsteth_) {
        WSTETH = wsteth_;
    }

    function asset() external view returns (address) {
        return WSTETH;
    }

    function positionToken() external pure returns (address) {
        return address(0);
    }

    function supplyCalls(uint256, address) external view returns (Call[] memory calls) {
        calls = new Call[](1);
        // Selector for a function WSTETH does not implement — reverts inside the forwarder.
        calls[0] = Call({target: WSTETH, data: abi.encodeWithSignature("thisFunctionDoesNotExist(uint256)", 1)});
    }

    function withdrawCalls(uint256, address) external pure returns (Call[] memory calls) {
        calls = new Call[](0);
    }

    function balanceOf(address) external pure returns (uint256) {
        return 0;
    }
}
