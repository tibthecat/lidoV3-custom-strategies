// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/**
 * @notice The one call MockAToken makes back into whichever pool mock deployed it.
 * @dev Real Aave's AToken._transfer calls
 *      Pool.finalizeTransfer(asset, from, to, amount, balanceFromBefore, balanceToBefore), which
 *      ultimately runs ValidationLogic.validateHFAndLtv on `from`. These mocks only need the
 *      sender, so the signature is narrowed to that.
 */
interface IMockAavePoolTransferGate {
    function finalizeTransfer(address from) external view;
}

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

    /**
     * @dev Health-factor gate on account-to-account transfers, mirroring real Aave. aTokens look
     * like ordinary ERC20s but their transfers route through Pool.finalizeTransfer, which re-checks
     * the *sender's* health factor afterwards — so an account with outstanding debt cannot move its
     * collateral out from under that debt.
     *
     * Without this, a mock aToken is a plain ERC20 and happily lets a leveraged account shed all of
     * its collateral, which is precisely the class of bug that then reverts only on mainnet. Any
     * strategy code that tries to pull collateral before repaying should fail here, in tests.
     *
     * Mints (`from == 0`) and burns (`to == 0`) are pool-driven; the pool checks health itself where
     * it matters (see MockAaveLeveragePool.withdraw), so they skip the hook.
     */
    function _update(address from, address to, uint256 value) internal override {
        super._update(from, to, value);

        if (from != address(0) && to != address(0)) {
            IMockAavePoolTransferGate(POOL).finalizeTransfer(from);
        }
    }
}
