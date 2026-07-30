// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {FeeRouterHarness} from "../mocks/FeeRouterHarness.sol";
import {PoolId} from "v4-core/types/PoolId.sol";
import {LaunchHookErrors} from "../../src/interfaces/Errors.sol";

contract FeeRouterTest is Test {
    FeeRouterHarness internal router;

    PoolId internal pool;
    address internal creator = address(0xC0FFEE);
    address internal alice = address(0xA11CE);
    address internal bob = address(0xB0B);

    // PROPOSED split (spec 1.8): 35/30/25/10 ops/creator/participation/buyback. Under Model A
    // bucket 4 is 0, so we also test a Model A split. bucketBps[0..3] = treasury/creator/rewards/sink.
    uint16[4] internal splitB = [uint16(3500), 3000, 2500, 1000];
    uint16[4] internal splitA = [uint16(4500), 3000, 2500, 0];

    function setUp() public {
        router = new FeeRouterHarness();
        pool = PoolId.wrap(bytes32(uint256(1)));
        router.setCreator(pool, creator);
    }

    // --- Invariant 14: split conservation (buckets sum to fee exactly; dust to bucket 1) ---

    // NOTE (2026-07-16): ALL FOUR buckets are now booked in ACC_PRECISION (1e18) space, not just
    // creator + rewards. Scaling before the bps division is what makes invariant 18 hold (a 3-wei
    // fee used to accrue the creator exactly zero). So treasury and sink de-scale here too.
    function test_split_conserves_exactly() public {
        router.accrueSplit(pool, alice, 1000, splitB, creator);
        (uint256 tAcc,, uint256 cAcc,, uint256 rAcc, uint256 sAcc,) = router.accrual(pool);
        // 1000 * 3000/10000 = 300; 1000 * 2500/10000 = 250; sink 1000*1000/10000 = 100; treasury = rest.
        assertEq(cAcc / 1e18, 300);
        assertEq(rAcc / 1e18, 250);
        assertEq(sAcc / 1e18, 100);
        assertEq(tAcc / 1e18, 1000 - 300 - 250 - 100); // treasury takes the remainder = 350
        // CONSERVATION, exact and in scaled space (no de-scaling rounding to hide behind).
        assertEq(tAcc + cAcc + rAcc + sAcc, uint256(1000) * 1e18);
    }

    function testFuzz_split_dustToTreasury_conserves(uint96 fee) public {
        vm.assume(fee > 0);
        router.accrueSplit(pool, alice, fee, splitB, creator);
        (uint256 tAcc,, uint256 cAcc,, uint256 rAcc, uint256 sAcc,) = router.accrual(pool);
        // Treasury takes the exact scaled remainder, so conservation is EXACT (inv.14). This is
        // stricter than the old de-scaled sum, which could absorb a sub-wei leak silently.
        assertEq(tAcc + cAcc + rAcc + sAcc, uint256(fee) * 1e18);
        // And the dust genuinely lands in treasury: its share is at least its nominal 3500 bps.
        assertGe(tAcc, (uint256(fee) * 1e18 * 3500) / 10_000);
    }

    function test_split_modelA_bucket4_isZero() public {
        router.accrueSplit(pool, alice, 1000, splitA, creator);
        (,,,,, uint256 sAcc,) = router.accrual(pool);
        assertEq(sAcc, 0); // Model A: no buyback bucket accrual
    }

    function test_split_zeroFee_noop() public {
        router.accrueSplit(pool, alice, 0, splitB, creator);
        (uint256 tAcc,,,,,,) = router.accrual(pool);
        assertEq(tAcc, 0);
    }

    // --- Invariant 18: creator-cut anti-grief (micro-swap spam cannot round the cut to zero) ---

    function test_creatorCut_microSwapSpam_accumulates() public {
        // 1000 tiny fees of 3 wei each. Naive per-event truncation of 3*3000/10000 = 0 would starve
        // the creator; the high-precision index (ACC_PRECISION) must accumulate the dust instead.
        for (uint256 i = 0; i < 1000; ++i) {
            router.accrueSplit(pool, alice, 3, splitB, creator);
        }
        (,, uint256 cAcc,,,,) = router.accrual(pool);
        // 1000 * (3 * 3000/10000) at full precision = 1000 * 0.9 = 900 wei accrued (not zeroed).
        assertEq(cAcc / 1e18, 900);
    }

    function testFuzz_creatorCut_matchesCumulative(uint16 nSwaps, uint96 feePer) public {
        vm.assume(nSwaps > 0 && nSwaps <= 500);
        vm.assume(feePer > 0 && feePer < 1e18);
        uint256 total;
        for (uint256 i = 0; i < nSwaps; ++i) {
            router.accrueSplit(pool, alice, feePer, splitB, creator);
            total += feePer;
        }
        (,, uint256 cAcc,,,,) = router.accrual(pool);
        // sum(creator claimable) == creatorFeeBps * cumulative fee within one wei rounding (inv.18).
        uint256 expected = (total * 3000) / 10000; // 3000 bps creator
        // The high-precision index means the accrued (de-scaled) is within 1 wei of the exact share.
        assertApproxEqAbs(cAcc / 1e18, expected, 1);
    }

    // --- creator claim: pull-based, watermark, no double-claim ---

    function test_creatorClaim_advancesWatermark() public {
        router.accrueSplit(pool, alice, 1000, splitB, creator);
        uint256 owed = router.settleCreatorClaim(pool, creator);
        assertEq(owed, 300);
        // A second claim with no new accrual reverts NothingToClaim (watermark caught up).
        vm.expectRevert(LaunchHookErrors.NothingToClaim.selector);
        router.settleCreatorClaim(pool, creator);
    }

    function test_creatorClaim_onlyBeneficiary() public {
        router.accrueSplit(pool, alice, 1000, splitB, creator);
        vm.expectRevert(LaunchHookErrors.NotBeneficiary.selector);
        router.settleCreatorClaim(pool, bob); // bob is not the creator
    }

    // --- Invariant 23 (stacked anti-wash): creator's OWN-pool volume earns ZERO activity score ---

    function test_ownPoolTrade_earnsNoActivityScore() public {
        // creator trades on their own pool: bucket-2 cut accrues, but bucket-3 activity == 0.
        router.accrueSplit(pool, creator, 1000, splitB, creator);
        uint256 epoch = router.currentEpoch(pool);
        assertEq(router.activityScore(pool, epoch, creator), 0); // NF2 own-pool exclusion

        // UPDATED 2026-07-16 (operator ruling, OVERDRAW_RULING_S5 section 2). This previously
        // asserted `epochPoolSize > 0`, i.e. that a creator-only trade parks bucket 3 in the epoch
        // pool for a later scorer to collect. That is exactly the "hold it for the first scorer"
        // behavior the ruling OVERTURNED: the creator trades first by construction, so it fires on
        // the opening trade of every launch, and the first scorer would sweep the creator's entire
        // crowd contribution, handing back the first-buyer edge that snipeStartBps (9473 bps) is
        // derived to cancel.
        //
        // Ruled behavior: with NO scorer, bucket 3 is ORPHANED and routed to the RESERVE (bucket 4)
        // at accrual time. The epoch pool must stay EMPTY, and the reserve must hold the value.
        assertEq(router.epochPoolSize(pool, epoch), 0, "orphaned value must not park in the epoch");
        (,,,,, uint256 sinkAccrued,) = router.accrual(pool);
        // bucket 3 (2500 bps) + bucket 4's own weight (1000 bps) both land in the reserve = 3500 bps.
        assertEq(sinkAccrued, (uint256(1000) * 1e18 * 3500) / 10_000, "orphaned value must reach the reserve");
    }

    function test_stackedWash_isNetNegative() public {
        // Worst case: creator == staker == trader, wash-trades 10_000 wei of fees on own pool.
        // Recapture = creator cut (3000 bps) + bucket-3 (ZERO, own-pool excluded) = 3000 wei.
        uint256 fee = 10_000;
        router.accrueSplit(pool, creator, fee, splitB, creator);
        uint256 creatorCut = router.settleCreatorClaim(pool, creator);
        // No reward claim: creator has zero activity score on own pool, claim would revert.
        // NOTE: read the epoch BEFORE vm.expectRevert. Previously this was written inline as
        // `settleRewardClaim(pool, creator, router.currentEpoch(pool))`, and because Solidity
        // evaluates the nested `router.currentEpoch(pool)` as its own external call FIRST, that
        // staticcall (which does not revert) consumed the expectRevert and the test failed with
        // "next call did not revert as expected". The own-pool exclusion was always working; the
        // test was mis-wired. Keep the read hoisted.
        uint256 epoch = router.currentEpoch(pool);
        vm.expectRevert(LaunchHookErrors.NothingToClaim.selector);
        router.settleRewardClaim(pool, creator, epoch);
        // Total recapture strictly less than the fee paid (inv.23: net-negative wash).
        assertLt(creatorCut, fee);
        assertEq(creatorCut, 3000);
    }

    // --- Invariant 19 + 21: reward conservation + multiplier-times-zero ---

    /// @notice Rewards are TIME-WEIGHTED, not epoch-pro-rata: you earn from fees that flow while
    ///         your activity score is live. Operator ruling 2026-07-16 (REWARD_SEMANTIC_RULING).
    ///
    /// @dev REWRITTEN 2026-07-16. This previously asserted `bOwed ~= aOwed * 3` (epoch pro-rata:
    ///      split the final pool by final activity share). **That semantic is not implementable
    ///      here, and the proof is the overdraw itself:** paying a participant their final share
    ///      requires the final total, the final total requires a closed epoch, and epochs never
    ///      close (rewards do not expire and the _rollEpoch trigger is unchosen). Paying a final
    ///      share before the final total exists IS the ~74% overdraw, restated.
    ///
    ///      So time-weighting is FORCED by two decisions already made (no-expiry + no-overdraw), not
    ///      chosen here. Alice earning more than her final pro-rata share is NOT extraction from
    ///      bob: bob's fees did not exist when alice's rewards accrued. She was present for flow he
    ///      was absent for, which is what every LP position that ever existed does, and is why
    ///      MasterChef is time-weighted. Epoch pro-rata is the strange one: it would pay a
    ///      late arrival a share of fees that flowed before they existed.
    ///
    ///      The test now asserts the MECHANISM, not a ratio, so it fails if the semantic drifts.
    function test_reward_timeWeighted_earnFromFlowWhileScored() public {
        // Split B bucket 3 = 2500 bps, so the reward share is a quarter of each fee.
        router.accrueSplit(pool, alice, 1000, splitB, creator); // alice's reward share: 250
        // Only alice is scored here, so she is entitled to ALL 250 of her own fee's reward share.
        router.accrueSplit(pool, bob, 3000, splitB, creator); // bob's reward share: 750
        // Now both are scored, alice 250 : bob 750, so bob's fee splits 25/75 between them.

        uint256 epoch = router.currentEpoch(pool);
        uint256 aOwed = router.settleRewardClaim(pool, alice, epoch);
        uint256 bOwed = router.settleRewardClaim(pool, bob, epoch);

        // alice = all 250 of her own flow + 25% of bob's 750 = 250 + 187.5 = 437 (floor).
        assertEq(aOwed, 437, "alice: her own flow, plus her share of the flow she was present for");
        // bob = 75% of his own 750 = 562.5 = 562 (floor). He earns NOTHING from alice's fee,
        // because he had no score when it flowed. This is the whole semantic in one number.
        assertEq(bOwed, 562, "bob: only the flow he was present for");

        // The early-and-active participant earns MORE than her final pro-rata share (250). Stated
        // out loud rather than concealed: that is the flywheel, not a leak.
        assertGt(aOwed, 250);

        // Conservation (inv.19) still binds: total paid never exceeds the epoch's pool.
        uint256 poolSize = router.epochPoolSize(pool, epoch) / 1e18;
        assertLe(aOwed + bOwed, poolSize);
    }

    function test_multiplierTimesZero_isZero() public {
        // A staker with a big multiplier but ZERO activity earns nothing (inv.21, securities-load-bearing).
        router.setMultiplierBps(pool, bob, 50_000); // 5.0x multiplier
        router.accrueSplit(pool, alice, 1000, splitB, creator); // only alice is active
        uint256 epoch = router.currentEpoch(pool);
        // bob never traded => zero activity score => claim reverts NothingToClaim.
        vm.expectRevert(LaunchHookErrors.NothingToClaim.selector);
        router.settleRewardClaim(pool, bob, epoch);
        assertEq(router.activityScore(pool, epoch, bob), 0);
    }

    function test_multiplier_scalesActiveScore() public {
        // With a 2.0x multiplier, an active trader's score is doubled vs a 1.0x trader on equal fees.
        router.setMultiplierBps(pool, bob, 20_000); // 2.0x
        router.accrueSplit(pool, alice, 1000, splitB, creator);
        router.accrueSplit(pool, bob, 1000, splitB, creator);
        uint256 epoch = router.currentEpoch(pool);
        assertEq(router.activityScore(pool, epoch, bob), router.activityScore(pool, epoch, alice) * 2);
    }

    // --- treasury sweep: to the immutable address, watermarked ---

    function test_treasurySweep_watermarks() public {
        router.accrueSplit(pool, alice, 1000, splitB, creator);
        uint256 owed = router.settleTreasurySweep(pool);
        assertEq(owed, 350); // treasury share + dust
        vm.expectRevert(LaunchHookErrors.NothingToClaim.selector);
        router.settleTreasurySweep(pool);
    }

    // --- the 7-day accrual-epoch trigger (operator ruling 2026-07-17): lazy roll on first fee
    //     at/after the fixed window expires. This is the anti-Howey must-stake-through boundary. ---

    /// A fee BEFORE the window expires stays in the same epoch; a fee AT/AFTER expiry rolls once,
    /// on the first swap after expiry (lazy). The prior epoch's earned score stays claimable.
    function test_epochTrigger_rollsOnFirstFeeAfterSevenDays() public {
        // First fee anchors epoch 0's window at "now".
        router.accrueSplit(pool, alice, 1000, splitB, creator);
        assertEq(router.currentEpoch(pool), 0, "first fee anchors epoch 0, does not roll");

        // Six days later: still inside the window, no roll.
        vm.warp(block.timestamp + 6 days);
        router.accrueSplit(pool, alice, 1000, splitB, creator);
        assertEq(router.currentEpoch(pool), 0, "within the 7-day window, no roll");
        uint256 aliceScoreE0 = router.activityScore(pool, 0, alice);
        assertGt(aliceScoreE0, 0);

        // Cross the 7-day boundary (now 8 days from anchor): the NEXT fee lazily rolls to epoch 1.
        vm.warp(block.timestamp + 2 days);
        router.accrueSplit(pool, bob, 1000, splitB, creator);
        assertEq(router.currentEpoch(pool), 1, "first fee at/after expiry rolls to epoch 1");

        // The roll re-anchors: bob's new score is metered in epoch 1, and epoch 0's scores are frozen.
        assertGt(router.activityScore(pool, 1, bob), 0, "new activity meters in the fresh epoch");
        assertEq(router.activityScore(pool, 1, alice), 0, "alice did not trade in epoch 1");
        assertEq(router.activityScore(pool, 0, alice), aliceScoreE0, "epoch 0 score is frozen, still claimable");
    }

    /// A pool idle across MULTIPLE windows rolls exactly once on the next fee (no empty back-fill).
    function test_epochTrigger_idleAcrossManyWindows_rollsOnce() public {
        router.accrueSplit(pool, alice, 1000, splitB, creator); // anchor epoch 0
        vm.warp(block.timestamp + 30 days); // ~4 windows pass with no activity
        router.accrueSplit(pool, bob, 1000, splitB, creator);
        assertEq(router.currentEpoch(pool), 1, "one roll on the next fee, not one-per-elapsed-window");
    }
}
