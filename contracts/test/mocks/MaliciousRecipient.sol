// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ILaunchHook} from "../../src/interfaces/ILaunchHook.sol";
import {PoolId} from "v4-core/types/PoolId.sol";

/// @title MaliciousCreatorRecipient
/// @notice A hostile creator-beneficiary contract for the steady-state reentrancy / anti-grief
///         properties (security-review NF1(a), NF3(d), invariants 16, 18). A creator can point their
///         beneficiary at a contract; this one reverts on receive and, when armed, tries to
///         re-enter the hook during a claim. The suite proves:
///           - a reverting creator recipient CANNOT brick a graduated swap (accrue-only, inv.15/16),
///             because the swap path never pushes to the creator; only the pull-based claim touches it;
///           - a reentrant claim CANNOT double-pull (checks-effects-interactions in _settleCreatorClaim).
/// @dev Two independent switches: `blockReceive` (revert on value receipt) and `reenterOnClaim`
///      (attempt to re-call claimCreatorFee from within the payout).
contract MaliciousCreatorRecipient {
    ILaunchHook public immutable hook;
    PoolId public poolId;

    bool public blockReceive;
    bool public reenterOnClaim;
    uint256 public reentryAttempts;

    constructor(ILaunchHook _hook) {
        hook = _hook;
    }

    function configure(PoolId _poolId, bool _blockReceive, bool _reenterOnClaim) external {
        poolId = _poolId;
        blockReceive = _blockReceive;
        reenterOnClaim = _reenterOnClaim;
    }

    /// @notice Trigger a claim as the creator (this contract is the immutable creator address).
    function pullCreatorFee() external {
        hook.claimCreatorFee(poolId);
    }

    receive() external payable {
        if (reenterOnClaim) {
            reentryAttempts += 1;
            // Attempt the double-pull. Expected to revert (NothingToClaim: watermark already
            // advanced before this interaction) or be a no-op; the suite asserts no extra value
            // leaves the hook.
            try hook.claimCreatorFee(poolId) {} catch {}
        }
        if (blockReceive) {
            revert("MaliciousCreatorRecipient: refuse funds");
        }
    }
}

/// @title MaliciousRouter
/// @notice A hostile router/integrator that, on being called back inside a graduated swap, tries to
///         re-enter the hook's swap/liquidity entry points (security-review NF1 / invariant 16). The
///         suite proves the steady-state `_splitLock` guard (and the accrue-only property) block any
///         double-accrue or nested-swap effect. Wiring the actual v4 swap call is a handler concern;
///         this mock only holds the reentry intent.
contract MaliciousRouter {
    address public target;
    bytes public reentryCalldata;
    bool public armed;
    uint256 public reentryAttempts;

    function arm(address _target, bytes calldata _data) external {
        target = _target;
        reentryCalldata = _data;
        armed = true;
    }

    /// @notice v4 would call back into an integrating contract; this simulates that callback trying
    ///         to re-enter the hook.
    function onCallback() external {
        if (armed && target != address(0)) {
            reentryAttempts += 1;
            (bool ok,) = target.call(reentryCalldata);
            ok; // the guard is expected to make the reentrant effect a no-op or a revert
        }
    }
}
