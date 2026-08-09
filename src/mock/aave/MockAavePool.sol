// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {MockAToken} from "./MockAToken.sol";

/**
 * @title MockAavePool
 * @notice Minimal Aave v3 Pool stand-in: supply-only, 1:1 mint/burn against a single asset, no
 *         interest accrual. Mirrors the subset of the real Aave v3 Pool interface that
 *         AaveStrategy calls (see the `IAavePool` interface in src/strategy/AaveStrategy.sol).
 * @dev No real Aave v3 market exists on some testnets (e.g. Hoodi), so this contract exists to be
 *      deployed live for fork tests (test/integration/aave-mock.test.sol), and broadcast onto a
 *      real testnet as a standing fixture via script/DeployAaveMock.s.sol, mirroring how
 *      src/mock/ggv/GGVVaultMock.sol backs GGVStrategy in both settings.
 */
contract MockAavePool {
    IERC20 public immutable ASSET;
    MockAToken public immutable A_TOKEN;

    error UnsupportedAsset(address asset);

    constructor(address asset_) {
        ASSET = IERC20(asset_);
        A_TOKEN = new MockAToken(address(this), "Mock Aave wstETH", "aWSTETH-mock");
    }

    function supply(
        address asset,
        uint256 amount,
        address onBehalfOf,
        uint16 /* referralCode */
    )
        external
    {
        if (asset != address(ASSET)) revert UnsupportedAsset(asset);
        require(ASSET.transferFrom(msg.sender, address(this), amount), "MockAavePool: transferFrom failed");
        A_TOKEN.mint(onBehalfOf, amount);
    }

    function withdraw(address asset, uint256 amount, address to) external returns (uint256) {
        if (asset != address(ASSET)) revert UnsupportedAsset(asset);
        A_TOKEN.burn(msg.sender, amount);
        require(ASSET.transfer(to, amount), "MockAavePool: transfer failed");
        return amount;
    }

    /**
     * @notice Health-factor gate that MockAToken calls on every account-to-account transfer.
     * @dev This pool is supply-only — it has no borrow surface, so no position it holds can ever be
     *      unhealthy and the check is a genuine no-op. It exists so MockAToken can carry one hook
     *      shape for both pool mocks; in MockAaveLeveragePool the equivalent check is real.
     */
    function finalizeTransfer(address) external pure {}
}
