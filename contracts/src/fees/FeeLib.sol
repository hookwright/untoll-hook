// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolId} from "v4-core/types/PoolId.sol";
import {LaunchHookEvents} from "../interfaces/Events.sol";
import {FeeRouter} from "./FeeRouter.sol";

/// @title FeeLib
/// @notice The locked four-bucket split arithmetic, deployed as a LINKED library (round 6,
///         EIP-170). The hook reaches it by DELEGATECALL, so the storage it writes is the hook's own
///         `_accrual[poolId]` and the FeeSplit event is emitted from the hook's address, exactly as
///         when this code was inlined at three call sites.
/// @dev Moved verbatim from FeeRouter._accrueLockedSplit. Same scaling (ACC_PRECISION first), same
///      rounding (protocol keeps the dust), same storage increments in the same order, same event.
library FeeLib {
    uint256 internal constant ACC_PRECISION = 1e18;
    uint256 internal constant BPS_DENOMINATOR = 10_000;

    /// @notice Book `fee` (fee > 0) into the locked split. Returns the scaled buyback share so the
    ///         caller can set its S3-3 accrued flag.
    function accrueLockedSplit(FeeRouter.BucketAccrual storage a, PoolId poolId, uint256 fee, uint16[4] memory bucketBps)
        public
        returns (uint256 toBuyback)
    {
        uint256 feeScaled = fee * ACC_PRECISION;
        uint256 toCreator = (feeScaled * bucketBps[1]) / BPS_DENOMINATOR;
        uint256 toCrew = (feeScaled * bucketBps[2]) / BPS_DENOMINATOR;
        toBuyback = (feeScaled * bucketBps[3]) / BPS_DENOMINATOR;
        uint256 toProtocol = feeScaled - toCreator - toCrew - toBuyback;
        a.treasuryAccrued += toProtocol;
        a.creatorAccrued += toCreator;
        a.crewAccrued += toCrew;
        a.sinkAccrued += toBuyback;
        emit LaunchHookEvents.FeeSplit(
            poolId,
            fee,
            toProtocol / ACC_PRECISION,
            toCreator / ACC_PRECISION,
            toCrew / ACC_PRECISION,
            toBuyback / ACC_PRECISION
        );
    }
}
