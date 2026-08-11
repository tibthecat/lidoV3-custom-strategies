// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Call, ILendingVenueAdapter} from "src/interfaces/lending/ILendingVenueAdapter.sol";
import {IMorpho, Id, Market, MarketParams, Position} from "src/interfaces/morpho/IMorpho.sol";

/**
 * @title MorphoVenueAdapter
 * @notice LendingRouterStrategy venue adapter for supplying wstETH as the loan token of a single
 *         immutable Morpho Blue market.
 * @dev Stateless and immutable, like AaveVenueAdapter. The market is pinned as its five
 *      `MarketParams` components (a Morpho market is an immutable `(loan, collateral, oracle, irm,
 *      lltv)` tuple governance cannot change), rebuilt into a memory struct where Morpho's API needs
 *      one. `asset()` is the loan token and must equal WSTETH.
 *
 *      positionToken() is address(0): a Morpho supply position is internal singleton accounting, not
 *      an ERC20 — the router only relies on balanceOf(), never on a position token.
 *
 *      Known limitation (documented, not a bug): balanceOf() converts supply shares to assets with a
 *      plain `shares * totalAssets / totalShares` (rounding down), omitting Morpho's virtual
 *      share/asset offsets. This under-reports by at most rounding dust, which is the safe direction
 *      for sizing a withdrawal. Because Morpho converts a withdrawn asset amount back to shares
 *      rounding *up*, withdrawing exactly the full reported balance can round to one share more than
 *      is held and revert on a live market; the router therefore draws `min(balanceOf, remaining)`
 *      and this adapter is not used for share-exact full closes in this milestone.
 */
contract MorphoVenueAdapter is ILendingVenueAdapter {
    address public immutable WSTETH;
    IMorpho public immutable MORPHO;

    // ---- pinned market (MarketParams components) ----
    address public immutable LOAN_TOKEN;
    address public immutable COLLATERAL_TOKEN;
    address public immutable ORACLE;
    address public immutable IRM;
    uint256 public immutable LLTV;

    error ZeroArgument(string name);
    error LoanTokenMismatch(address loanToken, address wsteth);

    constructor(address wsteth_, address morpho_, MarketParams memory marketParams_) {
        if (wsteth_ == address(0)) revert ZeroArgument("wsteth");
        if (morpho_ == address(0)) revert ZeroArgument("morpho");
        // wstETH is supplied AS the loan token, so the market's loan token must be wstETH.
        if (marketParams_.loanToken != wsteth_) revert LoanTokenMismatch(marketParams_.loanToken, wsteth_);

        WSTETH = wsteth_;
        MORPHO = IMorpho(morpho_);
        LOAN_TOKEN = marketParams_.loanToken;
        COLLATERAL_TOKEN = marketParams_.collateralToken;
        ORACLE = marketParams_.oracle;
        IRM = marketParams_.irm;
        LLTV = marketParams_.lltv;
    }

    /// @notice Rebuilds the immutable market parameters into a memory struct for Morpho's API.
    function marketParams() public view returns (MarketParams memory) {
        return
            MarketParams({
                loanToken: LOAN_TOKEN, collateralToken: COLLATERAL_TOKEN, oracle: ORACLE, irm: IRM, lltv: LLTV
            });
    }

    /// @notice The market id, keccak256(abi.encode(MarketParams)).
    function marketId() public view returns (Id) {
        return Id.wrap(keccak256(abi.encode(marketParams())));
    }

    /// @inheritdoc ILendingVenueAdapter
    function asset() external view returns (address) {
        return WSTETH;
    }

    /// @inheritdoc ILendingVenueAdapter
    function positionToken() external pure returns (address) {
        return address(0);
    }

    /// @inheritdoc ILendingVenueAdapter
    /// @dev Approve the singleton then supply as the loan token, crediting supply shares to `holder`.
    function supplyCalls(uint256 amount, address holder) external view returns (Call[] memory calls) {
        calls = new Call[](2);
        calls[0] =
            Call({target: WSTETH, data: abi.encodeWithSelector(IERC20.approve.selector, address(MORPHO), amount)});
        calls[1] = Call({
            target: address(MORPHO),
            data: abi.encodeWithSelector(IMorpho.supply.selector, marketParams(), amount, uint256(0), holder, bytes(""))
        });
    }

    /// @inheritdoc ILendingVenueAdapter
    /// @dev holder == onBehalf == receiver; msg.sender (the forwarder) is onBehalf, so no
    ///      Morpho authorization is required for the withdrawal.
    function withdrawCalls(uint256 amount, address holder) external view returns (Call[] memory calls) {
        calls = new Call[](1);
        calls[0] = Call({
            target: address(MORPHO),
            data: abi.encodeWithSelector(IMorpho.withdraw.selector, marketParams(), amount, uint256(0), holder, holder)
        });
    }

    /// @inheritdoc ILendingVenueAdapter
    function balanceOf(address holder) external view returns (uint256) {
        Position memory p = MORPHO.position(marketId(), holder);
        if (p.supplyShares == 0) return 0;
        Market memory m = MORPHO.market(marketId());
        if (m.totalSupplyShares == 0) return 0;
        return p.supplyShares * m.totalSupplyAssets / m.totalSupplyShares;
    }
}
