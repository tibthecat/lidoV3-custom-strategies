// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IAavePool} from "src/interfaces/aave/IAavePool.sol";
import {Call, ILendingVenueAdapter} from "src/interfaces/lending/ILendingVenueAdapter.sol";

/**
 * @title AaveVenueAdapter
 * @notice LendingRouterStrategy venue adapter for supplying wstETH to an Aave v3 market.
 * @dev A mechanical extraction of AaveStrategy's supply/withdraw call sequences
 *      (AaveStrategy.supply and AaveStrategy.requestExitByWsteth) into the venue-adapter shape.
 *      Stateless and immutable: no storage, no roles, no funds. The aToken address is passed in at
 *      construction rather than derived via AAVE_POOL.getReserveData(WSTETH) for exactly the reason
 *      AaveStrategy documents — Aave v3's ReserveData layout has shifted across protocol versions,
 *      so decoding it on-chain would couple correctness to a specific Aave fork.
 */
contract AaveVenueAdapter is ILendingVenueAdapter {
    address public immutable WSTETH;
    IAavePool public immutable AAVE_POOL;
    /// @notice The Aave v3 aToken for WSTETH ("aWSTETH") on AAVE_POOL.
    IERC20 public immutable A_WSTETH;

    error ZeroArgument(string name);

    constructor(address wsteth_, address aavePool_, address aToken_) {
        if (wsteth_ == address(0)) revert ZeroArgument("wsteth");
        if (aavePool_ == address(0)) revert ZeroArgument("aavePool");
        if (aToken_ == address(0)) revert ZeroArgument("aToken");
        WSTETH = wsteth_;
        AAVE_POOL = IAavePool(aavePool_);
        A_WSTETH = IERC20(aToken_);
    }

    /// @inheritdoc ILendingVenueAdapter
    function asset() external view returns (address) {
        return WSTETH;
    }

    /// @inheritdoc ILendingVenueAdapter
    function positionToken() external view returns (address) {
        return address(A_WSTETH);
    }

    /// @inheritdoc ILendingVenueAdapter
    /// @dev Approve the pool then supply, crediting aWSTETH to `holder`. Same two calls
    ///      AaveStrategy.supply issues after minting.
    function supplyCalls(uint256 amount, address holder) external view returns (Call[] memory calls) {
        calls = new Call[](2);
        calls[0] =
            Call({target: WSTETH, data: abi.encodeWithSelector(IERC20.approve.selector, address(AAVE_POOL), amount)});
        calls[1] = Call({
            target: address(AAVE_POOL),
            data: abi.encodeWithSelector(IAavePool.supply.selector, WSTETH, amount, holder, uint16(0))
        });
    }

    /// @inheritdoc ILendingVenueAdapter
    /// @dev Aave's withdraw() is synchronous — `amount` wstETH is back at `holder` when the call
    ///      returns. Same single call AaveStrategy.requestExitByWsteth issues.
    function withdrawCalls(uint256 amount, address holder) external view returns (Call[] memory calls) {
        calls = new Call[](1);
        calls[0] = Call({
            target: address(AAVE_POOL),
            data: abi.encodeWithSelector(IAavePool.withdraw.selector, WSTETH, amount, holder)
        });
    }

    /// @inheritdoc ILendingVenueAdapter
    /// @dev Live aWSTETH balance — rebases upward with accrued Aave interest.
    function balanceOf(address holder) external view returns (uint256) {
        return A_WSTETH.balanceOf(holder);
    }
}
