// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {FeeRouterHarness} from "./FeeRouterHarness.sol";
import {MockHookToken} from "./MockHookToken.sol";
import {PoolId} from "v4-core/types/PoolId.sol";

/// @title FlashStakeActor
/// @notice Drives the stake-timing / no-flash-stake property (security-review NF4 / invariant 22).
///         It stakes the multiplier only at the epoch boundary (the flash-stake attack) and lets the
///         test assert the multiplier applied to activity accrued at 1.0x captures NO extra reward.
/// @dev Because the split books activity WITH the multiplier read AT THE TIME of the trade
///      (FeeRouter._accrueSplit reads _stakeMultiplierBps per event), a multiplier that flips to
///      1.5x only at epoch close cannot retroactively lift activity that was metered at 1.0x. This
///      actor exercises exactly that ordering: trade-then-stake vs stake-then-trade.
contract FlashStakeActor {
    FeeRouterHarness public immutable router;
    MockHookToken public immutable hookToken;

    constructor(FeeRouterHarness _router, MockHookToken _hookToken) {
        router = _router;
        hookToken = _hookToken;
    }

    /// @notice Meter a trade at the current multiplier (whatever is set now).
    function tradeAtCurrentMultiplier(PoolId poolId, uint256 fee, uint16[4] calldata bucketBps, address creator)
        external
    {
        router.accrueSplit(poolId, address(this), fee, bucketBps, creator);
    }

    /// @notice The flash-stake move: bump the multiplier in the harness AFTER activity was metered.
    ///         The suite asserts this does not change already-metered activity scores.
    function flashStakeAtBoundary(PoolId poolId, uint256 bps) external {
        router.setMultiplierBps(poolId, address(this), bps);
    }
}

/// @title WashFarmerActor
/// @notice Drives the stacked anti-wash property (security-review NF2 / invariant 23). It plays the
///         worst case: an actor who is simultaneously trader + creator + staker on their OWN pool,
///         wash-trading self-generated volume to try to recapture more than the fee paid.
/// @dev The design defense (FeeRouter._accrueSplit): a creator's OWN-pool trade earns the bucket-2
///      creator cut but accrues ZERO bucket-3 activity score (actor == creator branch). This actor
///      lets the test measure recapture = (creator cut on own volume) + (bucket-3 share, which is
///      ZERO for own-pool volume) and assert it is strictly less than fee paid.
contract WashFarmerActor {
    FeeRouterHarness public immutable router;

    constructor(FeeRouterHarness _router) {
        router = _router;
    }

    /// @notice Wash a fee where this actor is ALSO the pool creator (the stacked case).
    function washOwnPool(PoolId poolId, uint256 fee, uint16[4] calldata bucketBps) external {
        // actor == creator == this: exercises the NF2 own-pool exclusion branch.
        router.accrueSplit(poolId, address(this), fee, bucketBps, address(this));
    }

    /// @notice Wash a fee on a pool this actor did NOT create (they only get bucket-3 pro-rata).
    function washForeignPool(PoolId poolId, uint256 fee, uint16[4] calldata bucketBps, address creator) external {
        router.accrueSplit(poolId, address(this), fee, bucketBps, creator);
    }

    function claimCreator(PoolId poolId) external returns (uint256) {
        return router.settleCreatorClaim(poolId, address(this));
    }

    function claimReward(PoolId poolId, uint256 epoch) external returns (uint256) {
        return router.settleRewardClaim(poolId, address(this), epoch);
    }
}
