// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {FeeRouter} from "../../src/fees/FeeRouter.sol";
import {PoolId} from "v4-core/types/PoolId.sol";

/// @title FeeRouterHarness
/// @notice A concrete, testable subclass of the abstract FeeRouter that exposes the internal
///         accrue-only split and the pull settlements for direct unit + invariant testing WITHOUT
///         standing up the full v4 PoolManager. This isolates the four-bucket conservation math
///         (security-review invariants 14, 18, 19, 21, 23, 24) so a fuzzer can hammer it in
///         isolation (Proofs and Refutations: test the lemma directly, not only the theorem).
/// @dev The harness wires the two abstract hooks: a settable per-pool creator, and a settable
///      stake multiplier so invariants 21/22/23 (multiplier-times-zero, flash-stake, stacked wash)
///      can be exercised. It adds NO logic to the split itself; it only makes the internals callable.
contract FeeRouterHarness is FeeRouter {
    mapping(PoolId => address) internal _creator;
    // poolId => who => multiplierBps (0 sentinel means "use default 1.0x")
    mapping(PoolId => mapping(address => uint256)) internal _mult;

    // --- setters the tests use to shape the world ---

    function setCreator(PoolId poolId, address creator) external {
        _creator[poolId] = creator;
    }

    function setMultiplierBps(PoolId poolId, address who, uint256 bps) external {
        _mult[poolId][who] = bps;
    }

    // --- expose the accrue-only split (the swap-path effect) ---

    function accrueSplit(PoolId poolId, address actor, uint256 fee, uint16[4] calldata bucketBps, address creator)
        external
    {
        _accrueSplit(poolId, actor, fee, bucketBps, creator);
    }

    function rollEpoch(PoolId poolId) external {
        _rollEpoch(poolId);
    }

    // --- expose the pull settlements (return the owed amount; no real transfer here) ---

    function settleCreatorClaim(PoolId poolId, address caller) external returns (uint256) {
        return _settleCreatorClaim(poolId, caller);
    }

    function settleRewardClaim(PoolId poolId, address caller, uint256 epochIndex) external returns (uint256) {
        return _settleRewardClaim(poolId, caller, epochIndex);
    }

    function settleTreasurySweep(PoolId poolId) external returns (uint256) {
        return _settleTreasurySweep(poolId);
    }

    // --- accrual readers for assertions ---

    function accrual(PoolId poolId)
        external
        view
        returns (
            uint256 treasuryAccrued,
            uint256 treasurySwept,
            uint256 creatorAccrued,
            uint256 creatorClaimed,
            uint256 rewardPoolAccrued,
            uint256 sinkAccrued,
            uint256 sinkSwept
        )
    {
        BucketAccrual storage a = _accrual[poolId];
        return (
            a.treasuryAccrued,
            a.treasurySwept,
            a.creatorAccrued,
            a.creatorClaimed,
            a.rewardPoolAccrued,
            a.sinkAccrued,
            a.sinkSwept
        );
    }

    function currentEpoch(PoolId poolId) external view returns (uint256) {
        return _currentEpoch[poolId];
    }

    function activityScore(PoolId poolId, uint256 epoch, address who) external view returns (uint256) {
        return _epochs[poolId][epoch].activityScore[who];
    }

    function totalActivityScore(PoolId poolId, uint256 epoch) external view returns (uint256) {
        return _epochs[poolId][epoch].totalActivityScore;
    }

    function epochPoolSize(PoolId poolId, uint256 epoch) external view returns (uint256) {
        return _epochs[poolId][epoch].poolSize;
    }

    // --- FeeRouter abstract hooks ---

    function _creatorOf(PoolId poolId) internal view override returns (address) {
        return _creator[poolId];
    }

    function _stakeMultiplierBps(PoolId poolId, address who) internal view override returns (uint256) {
        uint256 m = _mult[poolId][who];
        return m == 0 ? BPS_DENOMINATOR : m; // default neutral 1.0x (Model A)
    }
}
