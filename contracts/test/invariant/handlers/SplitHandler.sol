// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {CommonBase} from "forge-std/Base.sol";
import {StdCheats} from "forge-std/StdCheats.sol";
import {StdUtils} from "forge-std/StdUtils.sol";
import {FeeRouterHarness} from "../../mocks/FeeRouterHarness.sol";
import {PoolId} from "v4-core/types/PoolId.sol";
import {LaunchHookErrors} from "../../../src/interfaces/Errors.sol";

/// @title SplitHandler
/// @notice Drives random fee-split + claim sequences against the FeeRouterHarness so the invariant
///         suite can assert conservation across ANY reachable ordering (security-review invariants
///         14, 18, 19, 21, 23, 24). Maintains GHOST totals the invariant checks against.
/// @dev The handler bounds every input (Foundry best practice; a bounded actor space is what makes
///      the fuzzer productive rather than mostly-reverting). It targets ONE pool for depth.
contract SplitHandler is CommonBase, StdCheats, StdUtils {
    FeeRouterHarness public immutable router;
    PoolId public immutable pool;
    address public immutable creator;

    address[] public actors;

    // --- ghost accounting (the source of truth the invariant compares against) ---
    uint256 public ghost_totalFee; // every wei of fee ever split
    uint256 public ghost_totalCreatorClaimed;
    uint256 public ghost_totalRewardClaimed;
    uint256 public ghost_totalTreasurySwept;

    uint16[4] internal _split = [uint16(3500), 3000, 2500, 1000];

    // --- the accrual ratchet (moved here 2026-07-19; see NoRugInvariant for why) ---
    //
    // High-water marks for "no booked accrual ever decreases". These MUST live in the handler.
    // They used to live in the invariant contract, written from inside `invariant_06_...`, and
    // Foundry REVERTS state changes made inside an `invariant_` function. So every high-water mark
    // read back as a fresh zero on every call, the assertion was `assertGe(accrued, 0)`, and it
    // could not fail for any implementation, including a deliberately rugging one. It passed
    // vacuously. The handler is the only place in the invariant harness whose writes persist,
    // which is why `LaunchHandler` already keeps its `ghost_maxPhase` / `ghost_polHigh` ratchets
    // here and asserts the violation COUNTER from the invariant. Same shape, same reason.
    uint256 public hw_treasuryAccrued;
    uint256 public hw_creatorAccrued;
    uint256 public hw_rewardAccrued;
    uint256 public hw_sinkAccrued;

    /// @notice Times any booked accrual was observed to go DOWN. The invariant asserts this is 0.
    uint256 public ghost_accrualDecreases;

    /// @notice Ratchet the high-water marks and count any decrease. Called after every action, so
    ///         the check runs on every intermediate state the fuzzer reaches, not only on the
    ///         states the invariant happens to sample.
    function _ratchet() internal {
        (uint256 tAcc,, uint256 cAcc,, uint256 rAcc, uint256 sAcc,) = router.accrual(pool);
        if (tAcc < hw_treasuryAccrued) ghost_accrualDecreases++;
        else hw_treasuryAccrued = tAcc;
        if (cAcc < hw_creatorAccrued) ghost_accrualDecreases++;
        else hw_creatorAccrued = cAcc;
        if (rAcc < hw_rewardAccrued) ghost_accrualDecreases++;
        else hw_rewardAccrued = rAcc;
        if (sAcc < hw_sinkAccrued) ghost_accrualDecreases++;
        else hw_sinkAccrued = sAcc;
    }

    constructor(FeeRouterHarness _router, PoolId _pool, address _creator) {
        router = _router;
        pool = _pool;
        creator = _creator;
        // A small, fixed actor set (including the creator) so wash/stacked cases (inv.23) are reachable.
        actors.push(creator);
        actors.push(address(0xA11CE));
        actors.push(address(0xB0B));
        actors.push(address(0xCA401));
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[bound(seed, 0, actors.length - 1)];
    }

    // --- actions the fuzzer sequences ---

    function split(uint256 actorSeed, uint96 fee) external {
        uint256 f = bound(uint256(fee), 0, 1e24);
        address actor = _actor(actorSeed);
        router.accrueSplit(pool, actor, f, _split, creator);
        ghost_totalFee += f;
        _ratchet();
    }

    function claimCreator() external {
        try router.settleCreatorClaim(pool, creator) returns (uint256 amt) {
            ghost_totalCreatorClaimed += amt;
        } catch {}
        _ratchet();
    }

    function claimReward(uint256 actorSeed, uint256 epochSeed) external {
        address actor = _actor(actorSeed);
        uint256 epoch = bound(epochSeed, 0, router.currentEpoch(pool));
        try router.settleRewardClaim(pool, actor, epoch) returns (uint256 amt) {
            ghost_totalRewardClaimed += amt;
        } catch {}
        _ratchet();
    }

    function sweepTreasury() external {
        try router.settleTreasurySweep(pool) returns (uint256 amt) {
            ghost_totalTreasurySwept += amt;
        } catch {}
        _ratchet();
    }

    function rollEpoch() external {
        router.rollEpoch(pool);
        _ratchet();
    }

    function setMultiplier(uint256 actorSeed, uint256 bps) external {
        router.setMultiplierBps(pool, _actor(actorSeed), bound(bps, 5_000, 50_000));
        _ratchet();
    }
}
