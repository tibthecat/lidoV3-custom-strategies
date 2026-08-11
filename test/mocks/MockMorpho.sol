// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {IMorpho, Id, Market, MarketParams, Position} from "src/interfaces/morpho/IMorpho.sol";
import {IMorphoFlashLoanCallback} from "src/interfaces/morpho/IMorphoFlashLoanCallback.sol";
import {IMorphoOracle} from "src/interfaces/morpho/IMorphoOracle.sol";
import {IMorphoRepayCallback} from "src/interfaces/morpho/IMorphoRepayCallback.sol";
import {IMorphoSupplyCollateralCallback} from "src/interfaces/morpho/IMorphoSupplyCollateralCallback.sol";

/**
 * @title MockMorpho
 * @notice Minimal Morpho Blue singleton stand-in for MorphoLeverageStrategy unit/integration tests.
 * @dev Faithful to the mechanics the strategy depends on, and no more:
 *      - debt is tracked 1:1 in shares (no interest accrual), so borrowShares == borrow assets and
 *        the market's totalBorrow{Assets,Shares} move together;
 *      - callback ordering matches the real contract exactly — supplyCollateral credits collateral
 *        then calls onMorphoSupplyCollateral BEFORE pulling collateral; repay reduces debt then
 *        calls onMorphoRepay BEFORE pulling the loan token; flashLoan pushes then pulls;
 *      - health is checked after withdrawCollateral and borrow using the market's oracle price and
 *        lltv, so the caller-supplied post-condition edges the strategy asserts are reachable.
 *      Seed the mock with loan-token (WETH) liquidity via a direct transfer before borrow/flashLoan.
 *
 *      Shared-file note: a separate lending-router task may also add a Morpho mock. If they collide,
 *      extend this one rather than replacing it.
 */
contract MockMorpho is IMorpho {
    uint256 internal constant ORACLE_PRICE_SCALE = 1e36;
    uint256 internal constant WAD = 1e18;

    mapping(Id => mapping(address => Position)) internal _position;
    mapping(Id => Market) internal _market;
    mapping(Id => MarketParams) internal _idToMarketParams;
    mapping(address => mapping(address => bool)) public isAuthorized;
    /// @dev Number of setAuthorization calls made by each authorizer, so tests can assert the
    /// strategy authorizes a forwarder exactly once.
    mapping(address authorizer => uint256 count) public authorizationCallCount;

    error Unhealthy();
    error Unauthorized();
    error TransferFailed();

    // ---- collateral ----

    function supplyCollateral(MarketParams memory marketParams, uint256 assets, address onBehalf, bytes memory data)
        external
    {
        Id id = _id(marketParams);
        _idToMarketParams[id] = marketParams;

        _position[id][onBehalf].collateral += uint128(assets);

        if (data.length > 0) {
            IMorphoSupplyCollateralCallback(msg.sender).onMorphoSupplyCollateral(assets, data);
        }

        _pull(marketParams.collateralToken, assets);
    }

    function withdrawCollateral(MarketParams memory marketParams, uint256 assets, address onBehalf, address receiver)
        external
    {
        if (!_isSenderAuthorized(onBehalf)) revert Unauthorized();

        Id id = _id(marketParams);
        _position[id][onBehalf].collateral -= uint128(assets);

        if (!_isHealthy(marketParams, id, onBehalf)) revert Unhealthy();

        _push(marketParams.collateralToken, receiver, assets);
    }

    // ---- borrow / repay ----

    function borrow(
        MarketParams memory marketParams,
        uint256 assets,
        uint256, /* shares */
        address onBehalf,
        address receiver
    )
        external
        returns (uint256 assetsBorrowed, uint256 sharesBorrowed)
    {
        if (!_isSenderAuthorized(onBehalf)) revert Unauthorized();

        Id id = _id(marketParams);
        _position[id][onBehalf].borrowShares += uint128(assets);
        _market[id].totalBorrowAssets += uint128(assets);
        _market[id].totalBorrowShares += uint128(assets);

        if (!_isHealthy(marketParams, id, onBehalf)) revert Unhealthy();

        _push(marketParams.loanToken, receiver, assets);
        return (assets, assets);
    }

    function repay(
        MarketParams memory marketParams,
        uint256 assets,
        uint256 shares,
        address onBehalf,
        bytes memory data
    ) external returns (uint256 assetsRepaid, uint256 sharesRepaid) {
        // Shares == assets 1:1 in this mock. Callers pass either assets (partial) or shares
        // (close-all); the amount actually repaid/pulled is whichever was supplied.
        uint256 repaid = assets != 0 ? assets : shares;

        Id id = _id(marketParams);
        _position[id][onBehalf].borrowShares -= uint128(repaid);
        _market[id].totalBorrowAssets -= uint128(repaid);
        _market[id].totalBorrowShares -= uint128(repaid);

        if (data.length > 0) {
            IMorphoRepayCallback(msg.sender).onMorphoRepay(repaid, data);
        }

        _pull(marketParams.loanToken, repaid);
        return (repaid, repaid);
    }

    // ---- lending (loan token) — minimal, unused by the leverage strategy ----

    function supply(MarketParams memory marketParams, uint256 assets, uint256, address onBehalf, bytes memory)
        external
        returns (uint256, uint256)
    {
        Id id = _id(marketParams);
        _position[id][onBehalf].supplyShares += assets;
        _market[id].totalSupplyAssets += uint128(assets);
        _market[id].totalSupplyShares += uint128(assets);
        _pull(marketParams.loanToken, assets);
        return (assets, assets);
    }

    function withdraw(MarketParams memory marketParams, uint256 assets, uint256, address onBehalf, address receiver)
        external
        returns (uint256, uint256)
    {
        if (!_isSenderAuthorized(onBehalf)) revert Unauthorized();
        Id id = _id(marketParams);
        _position[id][onBehalf].supplyShares -= assets;
        _market[id].totalSupplyAssets -= uint128(assets);
        _market[id].totalSupplyShares -= uint128(assets);
        _push(marketParams.loanToken, receiver, assets);
        return (assets, assets);
    }

    // ---- flash loans ----

    function flashLoan(address token, uint256 assets, bytes calldata data) external {
        _push(token, msg.sender, assets);
        IMorphoFlashLoanCallback(msg.sender).onMorphoFlashLoan(assets, data);
        _pull(token, assets);
    }

    // ---- authorization ----

    function setAuthorization(address authorized, bool newIsAuthorized) external {
        isAuthorized[msg.sender][authorized] = newIsAuthorized;
        authorizationCallCount[msg.sender] += 1;
    }

    // ---- views ----

    function position(Id id, address user) external view returns (Position memory) {
        return _position[id][user];
    }

    function market(Id id) external view returns (Market memory) {
        return _market[id];
    }

    function idToMarketParams(Id id) external view returns (MarketParams memory) {
        return _idToMarketParams[id];
    }

    // ---- internal ----

    function _id(MarketParams memory marketParams) internal pure returns (Id) {
        return Id.wrap(keccak256(abi.encode(marketParams)));
    }

    function _isSenderAuthorized(address onBehalf) internal view returns (bool) {
        return msg.sender == onBehalf || isAuthorized[onBehalf][msg.sender];
    }

    /// @dev Mirrors Morpho's _isHealthy: borrowed <= collateral * price / 1e36 * lltv / 1e18.
    function _isHealthy(MarketParams memory marketParams, Id id, address user) internal view returns (bool) {
        uint256 borrowed = _position[id][user].borrowShares; // 1:1 shares==assets in this mock
        if (borrowed == 0) return true;

        uint256 price = IMorphoOracle(marketParams.oracle).price();
        uint256 collateral = _position[id][user].collateral;
        uint256 maxBorrow = (collateral * price / ORACLE_PRICE_SCALE) * marketParams.lltv / WAD;
        return borrowed <= maxBorrow;
    }

    function _pull(address token, uint256 amount) internal {
        if (amount == 0) return;
        if (!IERC20(token).transferFrom(msg.sender, address(this), amount)) revert TransferFailed();
    }

    function _push(address token, address to, uint256 amount) internal {
        if (amount == 0) return;
        if (!IERC20(token).transfer(to, amount)) revert TransferFailed();
    }
}
