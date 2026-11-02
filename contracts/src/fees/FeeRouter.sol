// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {PoolId} from "v4-core/types/PoolId.sol";
import {ILaunchHook} from "../interfaces/ILaunchHook.sol";
import {LaunchHookEvents} from "../interfaces/Events.sol";
import {LaunchHookErrors} from "../interfaces/Errors.sol";

/// @title FeeRouter
/// @notice The atomic four-bucket fee-split router (spec 1.8), ACCRUE-ONLY on the swap hot path.
///         Inherited by LaunchHook so the accrual state and the swap accounting live in one
///         contract and no external custody handoff happens on the hot path.
/// @dev REVIEW-CRITICAL. This is the always-on splitter's accrual core plus the two
///      MasterChef-style pull indexes (creator cut + participation rewards). It is authored to
///      hold security-review invariants 14 (split conservation), 15 (accrue-only, no external
///      call on the swap path), 18 (creator anti-grief rounding), 19/20 (reward conservation,
///      O(1) pull), and 24 (no admin drain of the reward pool or creator accrual).
///
///      Grounding:
///      - Security Engineering (Anderson): pull-over-push, fail-safe defaults, minimize the
///        trusted computing base on the hot path. Every recipient PULLS; the swap touches no
///        external contract, so a reverting/blocklisting/gas-griefing recipient can never brick
///        a swap.
///      - Mastering Ethereum (Antonopoulos/Wood): checks-effects-interactions, and gas metering
///        as DoS control (no function iterates the participant set; distribution is O(1)-per
///        claim, so a Sybil of dust accounts cannot gas-DoS a payout loop).
///
///      Model A: the fee asset is ETH/USDC and bucket 4 (buyback) weight is 0. The buyback route
///      is authored (BuyAndBurnSink) but not wired live (manifest lock: Model A first).
abstract contract FeeRouter {
    using LaunchHookEvents for *;

    /// @notice High-precision scale for the MasterChef-style perShare indexes so a bucket's
    ///         per-event share does NOT truncate to zero on tiny swaps (security-review NF3 /
    ///         invariant 18: micro-swap spam cannot round the creator cut to zero).
    uint256 internal constant ACC_PRECISION = 1e18;

    uint256 internal constant BPS_DENOMINATOR = 10_000;

    /// @notice The fixed accrual window for the bucket-3 reward epoch (operator ruling 2026-07-17).
    ///
    /// @dev THE MONEY EPOCH, NOT THE RUN. This is the mechanical accrual window that bounds how long a
    ///      metered activity score keeps earning from new flow. It is the anti-Howey "must-stake-through"
    ///      boundary (see _rollEpoch): when the window expires an old score stops earning from new fees,
    ///      so a participant must trade again to score again. It is deliberately SEPARATE from THE RUN
    ///      (the cosmetic weekly season in the product surface): they share no clock and no code couples
    ///      them, so the securities-load-bearing accrual window is never a marketing/season event. The
    ///      window is anchored per-pool at launch (an arbitrary per-pool phase), so the boundary is
    ///      offset from any global weekly season grid and the two never coincide by construction.
    uint256 internal constant EPOCH_DURATION = 7 days;

    // ----------------------------------------------------------------------------------------
    // Bucket accrual state (per launch, keyed by PoolId). NONE of this is admin-drainable; the
    // only decreases are rightful pull-based claims by the beneficiary (spec 3.1 / 3.4.5).
    // ----------------------------------------------------------------------------------------

    struct BucketAccrual {
        // Bucket 1 (treasury): a simple running accrual, swept pull-based to the treasury addr.
        uint256 treasuryAccrued;
        uint256 treasurySwept;
        // Bucket 2 (perpetual creator cut): single-beneficiary running accrual, high precision so
        // dust accumulates rather than truncating per-event (NF3). Claimed pull-based.
        uint256 creatorAccrued; // scaled by ACC_PRECISION
        uint256 creatorClaimed; // scaled by ACC_PRECISION
        // Bucket 3 (participation rewards): a per-epoch pool plus the activity bookkeeping the
        // pull-based O(1) claim reads. See RewardEpoch below.
        uint256 rewardPoolAccrued; // total bucket-3 quote accrued (scaled by ACC_PRECISION)
        // Bucket 4 (buyback sink): accrued but only routed under Model B; 0 under Model A.
        uint256 sinkAccrued;
        uint256 sinkSwept;
        // Anti-sniper punitive tax accrued as protocol-owned liquidity depth (spec 1.6 / inv.10).
        // This is NOT the four-bucket split: the punitive portion deepens POL for holders, never
        // routed to the team. There is NO withdraw path for this balance (non-custody, inv.6/24);
        // it is consumed only by the graduation flip's POL seed.
        uint256 polAccrued;
        // Crew bucket (locked split index 2, 2026-11-02): single-beneficiary accrual credited to the
        // pool's crew escrow, swept only by the pool's registered crew key. ACC_PRECISION-scaled.
        uint256 crewAccrued;
        uint256 crewSwept;
    }

    /// @notice Epoch bookkeeping for the activity-metered participation rewards (bucket 3).
    /// @dev Distribution NEVER iterates participants (security-review NF5 / invariant 20): the
    ///      epoch snapshots the total activity score and the pool size, and each participant PULLS
    ///      their pro-rata share, O(1) per claim, unclaimed rolling forward. Staking is a
    ///      GATE / MULTIPLIER on the ACTIVITY score, never a passive yield: multiplier * zero
    ///      activity == zero (invariant 21, the securities-load-bearing property).
    struct RewardEpoch {
        uint256 totalActivityScore; // sum of all participants' metered activity this epoch

        /// @dev THE ACCUMULATOR (rebuilt 2026-07-16). Scaled reward value owed per unit of activity
        ///      score, itself scaled by ACC_PRECISION. Monotonically non-decreasing.
        ///
        ///      WHY THIS EXISTS: the previous draft paid `poolSize * score / totalActivityScore`
        ///      computed AT CLAIM TIME, with no term for value already paid out of the epoch. That
        ///      is correct only if every claim happens after all activity is final. Claims interleave
        ///      with activity, so it overpaid: a sole scorer could take 100% of the pool, and the
        ///      next claimer's pro-rata was then computed against the FULL pool again as if nothing
        ///      had been paid. Measured at ~74% over (see OVERDRAW_FINDING.md). The docstring already
        ///      claimed "MasterChef-style pull indexes"; the code did a pro-rata snapshot. MasterChef
        ///      specifically does NOT divide at claim time, precisely because the pool and the
        ///      denominator move between claims. This is now actually the pattern it always claimed.
        uint256 accRewardPerShare;

        uint256 poolSize; // total scaled reward value ever credited to this epoch
        uint256 claimedValue; // total scaled value ever paid out of this epoch; MUST stay <= poolSize
        mapping(address => uint256) activityScore; // per-participant activity (multiplier-applied)

        /// @dev MasterChef rewardDebt: the portion of `score * accRewardPerShare` a participant is
        ///      NOT owed, because it accrued before their score existed or has already been paid.
        ///      Replaces the old `claimed` bool. That bool allowed exactly one claim per epoch, which
        ///      is wrong under an accumulator AND wrong for the product: rewards do not expire
        ///      (operator, 2026-07-16), so a participant must be able to claim again as more value
        ///      accrues to an epoch they scored in. The tokenomics ruling and the correctness fix
        ///      land on the same design from different directions.
        mapping(address => uint256) rewardDebt;
    }

    mapping(PoolId => BucketAccrual) internal _accrual;
    /// @dev S3-3: true once any pool has booked a wei to the buyback bucket. The first vault set is
    ///      immediate only while this is false; after it, the first set queues like any change.
    bool internal _buybackAccrued;

    function _markBuyback(uint256 scaled) internal {
        if (scaled != 0 && !_buybackAccrued) _buybackAccrued = true;
    }

    // Epochs: poolId => epochIndex => RewardEpoch. Current epoch index per pool tracked below.
    mapping(PoolId => mapping(uint256 => RewardEpoch)) internal _epochs;
    mapping(PoolId => uint256) internal _currentEpoch;

    /// @notice The block timestamp the CURRENT accrual epoch's 7-day window is anchored at, per pool.
    ///         Zero means "not yet anchored"; the first fee event on a pool anchors epoch 0 here (or
    ///         registration sets it at launch time). The lazy trigger (_maybeRollEpoch) rolls when
    ///         block.timestamp reaches this + EPOCH_DURATION. See EPOCH_DURATION and _rollEpoch.
    mapping(PoolId => uint64) internal _epochStart;

    // ----------------------------------------------------------------------------------------
    // The accrue-only split (called ONLY from the swap accounting path, bonding + graduated).
    // ----------------------------------------------------------------------------------------

    /// @notice Split `fee` into the four buckets and INCREMENT the pull-based accruals. Makes
    ///         ZERO external calls (security-review invariant 15). The fee itself is already held
    ///         by the hook as part of the v4 delta accounting; this only books who is owed what.
    /// @dev REVIEW-CRITICAL. Conservation (invariant 14): the four bucket shares sum EXACTLY
    ///      to `fee`; integer-rounding dust routes deterministically to bucket 1 (treasury),
    ///      never minted, never lost. checks-effects-interactions is trivially satisfied because
    ///      there is no external interaction at all here (that is the whole point of accrue-only).
    /// @param poolId the launch the fee was collected on
    /// @param actor the swapper (for bucket-3 activity metering; may be excluded if creator, NF2)
    /// @param fee the total fee collected on this event, in the fee asset
    /// @param bucketBps the immutable-per-launch split (snapshotted at init, spec 3.1)
    /// @param creator the immutable creator (for the NF2 own-pool exclusion check)
    function _accrueSplit(PoolId poolId, address actor, uint256 fee, uint16[4] memory bucketBps, address creator)
        internal
    {
        if (fee == 0) return;

        // Lazy epoch roll (operator ruling 2026-07-17): before metering this fee, roll the accrual
        // epoch if the fixed 7-day window has expired. This is the "first swap after expiry" trigger,
        // so newly-metered activity lands in a fresh epoch and stale scores stop earning from new flow.
        _maybeRollEpoch(poolId);

        // --- compute the four shares; dust to bucket 1 so sum(buckets) == fee exactly (inv.14) ---
        // ALL FOUR buckets are computed and stored in ACC_PRECISION space. Scaling FIRST is what
        // makes invariant 18 hold: the previous draft did `(fee * bps) / BPS_DENOMINATOR` and only
        // THEN multiplied by ACC_PRECISION, so the truncating division ran before the precision was
        // applied and a 3-wei fee accrued the creator exactly ZERO forever (micro-swap spam starved
        // the creator, the precise failure inv.18/NF3 exists to prevent). Scaling first preserves
        // the sub-wei remainder instead of discarding it.
        uint256 feeScaled = fee * ACC_PRECISION;
        uint256 toCreator = (feeScaled * bucketBps[1]) / BPS_DENOMINATOR;
        uint256 toRewards = (feeScaled * bucketBps[2]) / BPS_DENOMINATOR;
        uint256 toSink = (feeScaled * bucketBps[3]) / BPS_DENOMINATOR;
        // Treasury takes the remainder (its nominal share PLUS all rounding dust), which makes the
        // conservation identity hold with a single subtraction and no separate dust term. Because
        // every term is scaled, conservation is now EXACT in scaled space:
        //   toTreasury + toCreator + toRewards + toSink == fee * ACC_PRECISION, always.
        uint256 toTreasury = feeScaled - toCreator - toRewards - toSink;

        BucketAccrual storage a = _accrual[poolId];

        // --- effects only: increment pull-based accruals (no external interaction) ---
        // All four are ACC_PRECISION-scaled; each claim path de-scales and keeps the remainder.
        a.treasuryAccrued += toTreasury;
        a.creatorAccrued += toCreator;
        a.sinkAccrued += toSink;
        _markBuyback(toSink);
        // rewardPoolAccrued is booked below: bucket 3's destination depends on whether a scorer
        // exists. With no scorer the value is reserved instead (operator ruling, see below).

        // --- bucket-3 activity metering + distribution -------------------------------------
        // ORDER IS LOAD-BEARING. The actor's score is added FIRST, with their rewardDebt credited at
        // the CURRENT accRewardPerShare so they earn nothing retroactively from value that accrued
        // before they traded. Only THEN is this fee distributed, so the actor shares in their own
        // fee alongside existing scorers, which is the metering the design intends.
        if (toRewards > 0) {
            RewardEpoch storage e = _epochs[poolId][_currentEpoch[poolId]];

            // NF2: the creator earns NO activity score on their OWN pool (kills self-wash).
            if (actor != creator && actor != address(0)) {
                uint256 mult = _stakeMultiplierBps(poolId, actor); // 10_000 (1.0x) under Model A
                // multiplier * zero activity is still zero (invariant 21): an inactive staker scores
                // nothing, because scoreDelta is driven by the traded fee, not by the stake.
                uint256 scoreDelta = (toRewards * mult) / BPS_DENOMINATOR;
                if (scoreDelta > 0) {
                    e.rewardDebt[actor] += (scoreDelta * e.accRewardPerShare) / ACC_PRECISION;
                    e.activityScore[actor] += scoreDelta;
                    e.totalActivityScore += scoreDelta;
                    emit LaunchHookEvents.ActivityMetered(
                        poolId, actor, uint8(ILaunchHook.ActivityKind.Trade), scoreDelta
                    );
                }
            }

            if (e.totalActivityScore == 0) {
                // ORPHANED ACCRUAL (operator ruling 2026-07-16, OVERDRAW_RULING_S5 section 2).
                // Nobody has scored yet, so there is no denominator: `accRewardPerShare +=
                // toRewards / totalActivityScore` would divide by zero. This is NOT a corner case,
                // it fires on the opening trade of EVERY launch, because the creator trades first by
                // construction and is score-excluded.
                //
                // The value goes to the RESERVE (bucket 4) at accrual time. It is NOT held for the
                // first scorer to sweep: that would hand the first buyer the creator's entire crowd
                // contribution, re-creating exactly the edge that item 5 of the curve ruling spends
                // snipeStartBps (9473 bps) cancelling. It is also the deleted `_rollEpoch` carry
                // wearing a different hat: an unindexed quantity parked outside the accumulator
                // waiting to be swept is where double-claims live.
                //
                // Routing it here leaves the reward accounting ENTIRELY, so it cannot re-open the
                // overdraw class. Conservation is unaffected: the four buckets still sum to
                // feeScaled exactly, the value just lands in bucket 4 instead of bucket 3
                // (invariant 14 holds; verified). The wash-proof floor RISES from 45% (ops 35 +
                // reserve 10) to 70% in the orphaned case, so invariant 23 holds a fortiori.
                a.sinkAccrued += toRewards;
                _markBuyback(toRewards);
                emit LaunchHookEvents.OrphanedRewardToReserve(poolId, toRewards / ACC_PRECISION);
            } else {
                a.rewardPoolAccrued += toRewards;
                e.poolSize += toRewards;
                // Distribute across every current scorer, including the actor scored just above.
                e.accRewardPerShare += (toRewards * ACC_PRECISION) / e.totalActivityScore;
            }
        }

        // Event reports the human-scale (de-scaled) split so indexers see wei, not 1e18-scaled units.
        emit LaunchHookEvents.FeeSplit(
            poolId,
            fee,
            toTreasury / ACC_PRECISION,
            toCreator / ACC_PRECISION,
            toRewards / ACC_PRECISION,
            toSink / ACC_PRECISION
        );
    }

    // ----------------------------------------------------------------------------------------
    // Pull-based claims (the ONLY place value leaves the hook for a bucket recipient).
    // ----------------------------------------------------------------------------------------

    /// @notice Creator pulls their accrued perpetual cut. O(1), no loop, no push on the swap path.
    /// @dev REVIEW-CRITICAL. checks-effects-interactions: compute owed, update the watermark
    ///      (effect), THEN transfer (interaction). The transfer is the concrete impl's job (see
    ///      the hook, which uses the fee asset / v4 currency take); this base only settles the
    ///      accounting and returns the amount to pay so the derived contract does the transfer.
    /// @return amount the fee-asset amount owed (already de-scaled from ACC_PRECISION)
    function _settleCreatorClaim(PoolId poolId, address caller) internal returns (uint256 amount) {
        BucketAccrual storage a = _accrual[poolId];
        if (caller != _creatorOf(poolId)) revert LaunchHookErrors.NotBeneficiary();
        uint256 owedScaled = a.creatorAccrued - a.creatorClaimed;
        amount = owedScaled / ACC_PRECISION;
        if (amount == 0) revert LaunchHookErrors.NothingToClaim();
        // Effect BEFORE interaction: advance the watermark by exactly what we are paying (de-scaled
        // back up so dust below one wei stays accrued for the next claim, never lost, inv.18).
        a.creatorClaimed += amount * ACC_PRECISION;
    }

    /// @notice THE single definition of what an epoch owes a participant. Scaled by ACC_PRECISION.
    ///
    /// @dev Extracted 2026-07-16 (operator ruling, REWARD_SEMANTIC_RULING). This math previously
    ///      existed TWICE: once in _settleRewardClaim and once in LaunchHook.pendingRewards, the
    ///      view a UI reads. Both were the same wrong pro-rata snapshot, and fixing one would not
    ///      have fixed the other. A duplicated computation is a duplicated bug: the view would have
    ///      quoted users a balance the claim path could not pay, drifting per caller.
    ///
    ///      So the claim path and the view now share ONE function rather than two implementations of
    ///      one idea. They cannot disagree, because there is nothing to disagree with.
    ///
    ///      MasterChef: owed = what this score has accumulated, minus what it is not owed
    ///      (accrued before the score existed, or already paid).
    function _pendingRewardScaled(RewardEpoch storage e, address who) internal view returns (uint256) {
        uint256 score = e.activityScore[who];
        if (score == 0) return 0; // multiplier * zero activity == zero (invariant 21)
        uint256 accumulated = (score * e.accRewardPerShare) / ACC_PRECISION;
        uint256 debt = e.rewardDebt[who];
        return accumulated > debt ? accumulated - debt : 0;
    }

    /// @notice Participant pulls their bucket-3 rewards for the CURRENT and prior epochs they have
    ///         not yet claimed. O(1) per epoch touched; the caller bounds how many epochs to sweep
    ///         so the claim is never an unbounded loop (gas-DoS safe, Mastering Ethereum).
    /// @dev REVIEW-CRITICAL. A TRUE MasterChef pull index (rebuilt 2026-07-16):
    ///      owed = score * accRewardPerShare - rewardDebt. It does NOT divide by
    ///      totalActivityScore at claim time; that was the overdraw (OVERDRAW_FINDING.md).
    ///      O(1), no loop, no participant iteration (invariant 20).
    ///
    ///      An unclaimed share STAYS IN THE EPOCH until pulled, and rolling the epoch does not touch
    ///      it (earned rewards never expire, operator 2026-07-16), so an old epoch stays claimable
    ///      forever and this takes an explicit `epochIndex` rather than assuming the current one.
    ///      Returns the amount owed for the derived contract to transfer.
    /// @param epochIndex the epoch to claim (the UI reads which epochs a user has activity in)
    function _settleRewardClaim(PoolId poolId, address caller, uint256 epochIndex) internal returns (uint256 amount) {
        RewardEpoch storage e = _epochs[poolId][epochIndex];

        uint256 owedScaled = _pendingRewardScaled(e, caller);
        if (owedScaled == 0) revert LaunchHookErrors.NothingToClaim();
        amount = owedScaled / ACC_PRECISION;
        if (amount == 0) revert LaunchHookErrors.NothingToClaim();

        // Effects before the derived contract's interaction. Advance the debt by EXACTLY what is
        // paid (re-scaled), so the sub-wei remainder stays owed and is paid by a later claim rather
        // than being lost (inv.18). Repeat claims are correct and expected: rewards do not expire.
        uint256 paidScaled = amount * ACC_PRECISION;
        e.rewardDebt[caller] += paidScaled;
        e.claimedValue += paidScaled;

        // THE GUARD, IN CODE (operator ruling 2026-07-16, OVERDRAW_RULING_S5).
        // The accumulator should make this unreachable, which is the whole point of the pattern.
        // It is asserted anyway, because the entire finding was that this exact property existed in
        // a COMMENT and nothing enforced it. A comment is not a guard. If this ever reverts, the
        // accounting is wrong and the swap path must fail closed rather than pay out money the
        // epoch never took in.
        if (e.claimedValue > e.poolSize) revert LaunchHookErrors.RewardOverdraw();
    }

    /// @notice The LOCKED four-bucket split (gate round 1, 2026-11-02). Index map:
    ///         [0] protocol (keeps the rounding dust), [1] creator, [2] crew, [3] UNTOLL buyback.
    ///         No activity metering and no epoch: the crew bucket is a single-beneficiary accrual.
    function _accrueLockedSplit(PoolId poolId, uint256 fee, uint16[4] memory bucketBps) internal {
        if (fee == 0) return;
        uint256 feeScaled = fee * ACC_PRECISION;
        uint256 toCreator = (feeScaled * bucketBps[1]) / BPS_DENOMINATOR;
        uint256 toCrew = (feeScaled * bucketBps[2]) / BPS_DENOMINATOR;
        uint256 toBuyback = (feeScaled * bucketBps[3]) / BPS_DENOMINATOR;
        uint256 toProtocol = feeScaled - toCreator - toCrew - toBuyback;
        BucketAccrual storage a = _accrual[poolId];
        a.treasuryAccrued += toProtocol;
        a.creatorAccrued += toCreator;
        a.crewAccrued += toCrew;
        a.sinkAccrued += toBuyback;
        _markBuyback(toBuyback);
        emit LaunchHookEvents.FeeSplit(
            poolId,
            fee,
            toProtocol / ACC_PRECISION,
            toCreator / ACC_PRECISION,
            toCrew / ACC_PRECISION,
            toBuyback / ACC_PRECISION
        );
    }

    /// @notice Settle a crew sweep (effect before the derived contract's interaction).
    function _settleCrewSweep(PoolId poolId) internal returns (uint256 amount) {
        BucketAccrual storage a = _accrual[poolId];
        amount = (a.crewAccrued - a.crewSwept) / ACC_PRECISION;
        if (amount == 0) revert LaunchHookErrors.NothingToClaim();
        a.crewSwept += amount * ACC_PRECISION;
    }

    /// @notice Settle a buyback sweep of bucket [3] (sinkAccrued is ACC_PRECISION-scaled).
    function _settleBuybackSweep(PoolId poolId) internal returns (uint256 amount) {
        BucketAccrual storage a = _accrual[poolId];
        amount = (a.sinkAccrued - a.sinkSwept) / ACC_PRECISION;
        if (amount == 0) revert LaunchHookErrors.NothingToClaim();
        a.sinkSwept += amount * ACC_PRECISION;
    }

    /// @notice Settle a treasury sweep of bucket-1 accrual. Anyone may trigger it; the value goes
    ///         only to the immutable treasury address (no admin discretion, spec 3.2).
    function _settleTreasurySweep(PoolId poolId) internal returns (uint256 amount) {
        BucketAccrual storage a = _accrual[poolId];
        // treasuryAccrued/treasurySwept are ACC_PRECISION-scaled watermarks (cumulative-ever), so
        // the outstanding amount is the difference, de-scaled to payable wei. The sub-wei remainder
        // stays booked and is paid by a later sweep, never lost (mirrors _settleCreatorClaim).
        uint256 owedScaled = a.treasuryAccrued - a.treasurySwept;
        amount = owedScaled / ACC_PRECISION;
        if (amount == 0) revert LaunchHookErrors.NothingToClaim();
        a.treasurySwept += amount * ACC_PRECISION; // effect before the derived contract's interaction
    }

    /// @notice Accrue the anti-sniper punitive tax as protocol-owned liquidity depth (spec 1.6 /
    ///         invariant 10). Pure accounting increment, no external call. This balance has NO
    ///         withdraw path; it is consumed only by the graduation flip's POL seed (non-custody).
    function _accrueTreasuryPOL(PoolId poolId, uint256 amount) internal {
        _accrual[poolId].polAccrued += amount;
    }

    /// @dev The punitive POL balance accrued for a pool (read by the flip to size the POL seed).
    function _polAccrued(PoolId poolId) internal view returns (uint256) {
        return _accrual[poolId].polAccrued;
    }

    /// @notice Advance the reward epoch. Nothing else. Value earned in an epoch stays claimable in
    ///         THAT epoch, forever; rolling only decides where NEW activity is metered.
    ///
    /// @dev OPERATOR DECISION 2026-07-16: unclaimed participation rewards do NOT expire. A
    ///      participant earned that value through metered activity, so it is theirs indefinitely and
    ///      the anti-rug brand does not take back earned rewards. The unclaimed remainder sitting in
    ///      an old epoch is a PERMANENT LIABILITY of the bucket, and that is intended and correct.
    ///
    ///      This is also the root fix for the invariant_19_24_noOverdraw failure (2026-07-16). The
    ///      previous draft carried the closing epoch's unclaimed remainder into the next epoch's
    ///      poolSize while ALSO leaving the closing epoch fully claimable (`claimed[]`,
    ///      `activityScore`, and `totalActivityScore` were untouched, and _settleRewardClaim accepts
    ///      any epochIndex). The same value was therefore claimable in both epochs, and total pulls
    ///      could exceed total fee. The two doc comments contradicted each other: _settleRewardClaim
    ///      said unclaimed "stays in the epoch until they pull it" (no carry), while this function
    ///      claimed to carry it forward. Both were implemented; that WAS the overdraw. Deleting the
    ///      carry removes the double-count at the source rather than patching a guard on top of it.
    ///      _settleRewardClaim's reading is the one that survives, and it is now the only one.
    ///
    ///      Consequence for invariant 19: nothing is "stranded", because nothing needs to move. An
    ///      unclaimed share is not lost, it is still sitting in its own epoch waiting to be pulled.
    ///      No participant set is ever iterated (O(1), inv.20).
    ///
    ///      THE TRIGGER (operator ruling 2026-07-17): a FIXED 7-day accrual window, lazy-rolled on the
    ///      first fee event at or after the window expires (see _maybeRollEpoch + EPOCH_DURATION).
    ///      Epochs are what bound the window in which an activity score earns: roll the epoch and an
    ///      old score stops earning from new flow, so you must trade again to score again. That IS the
    ///      "must-stake-through", "active participation, never passive reflections" property the design
    ///      rests on (Howey). Invariant 21 only stops an IDLE STAKER from earning; nothing else stops a
    ///      ONCE-ACTIVE trader from earning forever except this roll, which is why the trigger is on
    ///      the critical path and is now WIRED rather than deferred.
    ///
    ///      This is the MONEY epoch, and it is NOT THE RUN (the cosmetic weekly season). The window is
    ///      anchored per-pool at launch, an arbitrary per-pool phase, so it shares no clock with the
    ///      global weekly season and the two boundaries never coincide. No code here reads, writes, or
    ///      references THE RUN; the coupling the world-system firewall forbids cannot occur.
    ///
    ///      Advances the epoch index and re-anchors the new window at the current timestamp. The prior
    ///      epoch stays fully claimable forever (earned rewards never expire, operator 2026-07-16).
    function _rollEpoch(PoolId poolId) internal {
        uint256 next = _currentEpoch[poolId] + 1;
        _currentEpoch[poolId] = next;
        _epochStart[poolId] = uint64(block.timestamp);
        emit LaunchHookEvents.EpochRolled(poolId, next, uint64(block.timestamp));
    }

    /// @notice The lazy 7-day epoch trigger. Anchors epoch 0's window on the first fee event, then
    ///         rolls once the fixed window has expired. Called at the top of _accrueSplit (the only
    ///         place activity is metered), so the roll happens exactly on "the first swap after expiry".
    /// @dev A single roll per call: if a pool sits idle across several windows, the next fee event
    ///      opens ONE fresh window (there is no back-fill of empty epochs, which would only create
    ///      unfunded epochs nobody scored in). The anti-Howey property holds regardless: a stale score
    ///      stops earning from new flow the moment the window it earned in is no longer current.
    function _maybeRollEpoch(PoolId poolId) internal {
        uint64 start = _epochStart[poolId];
        if (start == 0) {
            // First fee on this pool: anchor epoch 0's accrual window here (covers the harness/direct
            // paths that do not go through registerLaunch, which anchors it at launch time instead).
            _epochStart[poolId] = uint64(block.timestamp);
            return;
        }
        if (block.timestamp >= uint256(start) + EPOCH_DURATION) {
            _rollEpoch(poolId);
        }
    }

    // ----------------------------------------------------------------------------------------
    // Hooks for the derived contract to supply (kept abstract so FeeRouter has no v4 dependency
    // beyond the PoolId type; the hook wires the real creator lookup and the token multiplier).
    // ----------------------------------------------------------------------------------------

    /// @dev The immutable creator/beneficiary for a pool (supplied by LaunchHook's launch state).
    function _creatorOf(PoolId poolId) internal view virtual returns (address);

    /// @dev The stake multiplier in bps for `who` on `poolId`. Returns 10_000 (1.0x) under Model A
    ///      (no platform token); Model B reads the time-weighted IHookToken multiplier (NF4).
    function _stakeMultiplierBps(PoolId poolId, address who) internal view virtual returns (uint256);
}
