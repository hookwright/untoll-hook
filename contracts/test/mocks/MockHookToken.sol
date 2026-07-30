// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IHookToken} from "../../src/interfaces/IHookToken.sol";

/// @title MockHookToken
/// @notice A configurable IHookToken for the Model B staking-multiplier and flash-stake properties
///         (security-review invariants 21, 22). It models the read surface the hook consumes; the
///         time-weighting logic itself is tokenomics-architect's (a Model B / post-audit
///         deliverable), so this mock lets the suite exercise both the correct (time-weighted) and
///         the naive (snapshot) behavior to prove the hook consumes the read correctly and that a
///         flash-stake at epoch close captures nothing when the multiplier is time-weighted.
/// @dev Under Model A the real hook holds a zero IHookToken and never calls this; this mock exists
///      to test the Model B seam that IS authored on the hook side (_stakeMultiplierBps).
contract MockHookToken is IHookToken {
    bool internal _active;
    // poolId => who => multiplierBps
    mapping(bytes32 => mapping(address => uint256)) internal _mult;
    mapping(address => uint256) internal _discount;
    mapping(address => bool) internal _canLaunch;
    bool internal _canLaunchDefault = true;

    function setActive(bool a) external {
        _active = a;
    }

    function setMultiplier(bytes32 poolId, address who, uint256 bps) external {
        _mult[poolId][who] = bps;
    }

    function setDiscount(address who, uint256 bps) external {
        _discount[who] = bps;
    }

    function setCanLaunch(address who, bool allowed) external {
        _canLaunch[who] = allowed;
    }

    function setCanLaunchDefault(bool allowed) external {
        _canLaunchDefault = allowed;
    }

    // --- IHookToken ---

    function isActive() external view override returns (bool) {
        return _active;
    }

    function stakeMultiplierBps(bytes32 poolId, address who) external view override returns (uint256) {
        uint256 m = _mult[poolId][who];
        return m == 0 ? 10_000 : m;
    }

    function feeDiscountBps(address who) external view override returns (uint256) {
        return _discount[who];
    }

    function canLaunch(address creator) external view override returns (bool) {
        // If explicitly set false, honor it; else the default.
        if (_canLaunch[creator]) return true;
        return _canLaunchDefault;
    }
}
