// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IStrategyFactory} from "src/interfaces/IStrategyFactory.sol";
import {CompositeStrategy} from "src/strategy/CompositeStrategy.sol";
import {StrategyCallForwarder} from "src/strategy/StrategyCallForwarder.sol";

/**
 * @title CompositeStrategyFactory
 * @notice Deploys a CompositeStrategy implementation for Factory.createPoolFinish.
 *
 * @dev ORDERING PROBLEM (the one place this touches the two-phase deployment's assumptions).
 *      Children are strategies that need `POOL` at construction, and the pool address only exists
 *      inside `createPoolFinish` (passed to `deploy` here). So this factory cannot accept pre-built
 *      child addresses — it holds the child *factories* (as `deployBytes`) and, from within its own
 *      `deploy`, calls each `childFactory.deploy(pool, childDeployBytes[i])` to obtain child
 *      IMPLEMENTATION addresses for that pool. Those impls are handed to the CompositeStrategy
 *      constructor, and `CompositeStrategy.initialize` (run by the OssifiableProxy that `Factory` wraps
 *      this impl in) wraps each child impl in its own OssifiableProxy and initializes it. The composite
 *      never receives ETH here and does not connect anything to VaultHub, so it does not interact with
 *      the commitment hash beyond being the single `strategyFactory` the hash already commits to.
 *
 *      deployBytes = abi.encode(
 *          bool     allowListEnabled,   // the COMPOSITE's allowlist (the single user-facing gate)
 *          address[] childFactories,    // one IStrategyFactory per child
 *          uint16[]  weightsBps,        // seed weights, must sum to 10_000
 *          bytes[]   childDeployBytes   // per-child deployBytes forwarded to childFactory.deploy
 *      )
 *
 *      CHILD ALLOWLIST RULE (constraint 7). Under the "route all depositETH through the composite"
 *      resolution, children never call `depositETH`, and `forwarder_C` is not on any child's allowlist.
 *      Each child MUST therefore be deployed with its own allowlist DISABLED — the composite is the
 *      single allowlist gate. This factory cannot rewrite an opaque childDeployBytes blob, so it is the
 *      deployer's responsibility to encode `allowListEnabled = false` for every child; misconfiguring
 *      it surfaces immediately as a reverting supply during smoke testing, not as a silent hazard.
 */
contract CompositeStrategyFactory is IStrategyFactory {
    bytes32 public immutable STRATEGY_ID = keccak256("strategy.composite.v1");

    address public immutable STRATEGY_CALL_FORWARDER_IMPLEMENTATION;

    error LengthMismatch();
    error NoChildren();

    constructor() {
        STRATEGY_CALL_FORWARDER_IMPLEMENTATION = address(new StrategyCallForwarder());
    }

    /// @inheritdoc IStrategyFactory
    function deploy(address pool, bytes calldata deployBytes) external returns (address) {
        (
            bool allowListEnabled,
            address[] memory childFactories,
            uint16[] memory weightsBps,
            bytes[] memory childDeployBytes
        ) = abi.decode(deployBytes, (bool, address[], uint16[], bytes[]));

        if (childFactories.length == 0) revert NoChildren();
        if (childFactories.length != weightsBps.length || childFactories.length != childDeployBytes.length) {
            revert LengthMismatch();
        }

        // Deploy each child implementation for this pool via its own factory.
        address[] memory childImpls = new address[](childFactories.length);
        for (uint256 i = 0; i < childFactories.length; ++i) {
            childImpls[i] = IStrategyFactory(childFactories[i]).deploy(pool, childDeployBytes[i]);
        }

        return address(
            new CompositeStrategy(
                STRATEGY_ID, STRATEGY_CALL_FORWARDER_IMPLEMENTATION, pool, childImpls, weightsBps, allowListEnabled
            )
        );
    }
}
