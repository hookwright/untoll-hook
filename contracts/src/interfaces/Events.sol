// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {PoolId} from "v4-core/types/PoolId.sol";

/// @title LaunchHookEvents
/// @notice Canonical event schema for the LaunchHook suite. Kept in one library so the
///         subgraph, the UI, and every contract agree on names and indexing (spec 1.9:
///         the safety story must be machine-readable so third parties surface it for free).
/// @dev Events only. No logic. Indexed params chosen for filter efficiency (poolId, actor).
library LaunchHookEvents {
    // --- lifecycle ---

    /// @notice A new launch was initialized (pool created, curve params registered).
    /// @param poolId the v4 PoolId that carries this launch for its whole life
    /// @param token the deployed LaunchToken clone address
    /// @param creator the immutable creator/beneficiary bound at init
    /// @param graduationTarget the quote amount that triggers the graduation flip
    /// @param creatorAllocationBps disclosed pre-mint in bps (0 by default, never silent)
    event LaunchInitialized(
        PoolId indexed poolId,
        address indexed token,
        address indexed creator,
        uint96 graduationTarget,
        uint16 creatorAllocationBps
    );

    /// @notice The graduation flip completed atomically: curve off, POL seeded, mint
    ///         renounced, splitter armed. The one event a "graduated" badge reads.
    /// @param poolId the launch that graduated
    /// @param quoteSeeded quote seeded into the protocol-owned liquidity position
    /// @param tokensSeeded remaining curve inventory seeded into POL
    event Graduated(PoolId indexed poolId, uint256 quoteSeeded, uint256 tokensSeeded);

    // --- fee split (bonding AND post-graduation, same schema) ---

    /// @notice A fee event was split into the four buckets (accrue-only, no push).
    /// @param poolId the launch the fee was collected on
    /// @param fee the total fee collected on this event (sum of the four buckets)
    /// @param toTreasury bucket 1 share
    /// @param toCreator bucket 2 share
    /// @param toRewards bucket 3 share
    /// @param toSink bucket 4 share (0 under Model A)
    event FeeSplit(
        PoolId indexed poolId, uint256 fee, uint256 toTreasury, uint256 toCreator, uint256 toRewards, uint256 toSink
    );

    /// @notice A bucket recipient pulled its accrued balance (pull-over-push, spec 1.8).
    event CreatorFeeClaimed(PoolId indexed poolId, address indexed creator, uint256 amount);
    event RewardsClaimed(PoolId indexed poolId, address indexed participant, uint256 amount);
    event TreasurySwept(PoolId indexed poolId, address indexed treasury, uint256 amount);

    /// @notice A frozen sink reverted (or was off); fees fell back to treasury for THIS tx
    ///         only. Makes a griefed sink observable, never silent (security-review H1).
    event SinkFallback(PoolId indexed poolId, uint256 amount, bytes reason);

    // --- anti-sniper ---

    /// @notice A snipe-window buy paid the decaying punitive fee; the tax routed to POL
    ///         accrual, deepening the floor (spec 1.6), never to the team.
    event SnipeTaxToPOL(PoolId indexed poolId, address indexed buyer, uint256 tax);

    // --- participation / reputation (bucket 3 metering surface) ---

    /// @notice A participation action was metered for the active-rewards score (spec 1.8).
    /// @param kind 0=launch, 1=trade, 2=lp, 3=refer (see ILaunchHook.ActivityKind)
    event ActivityMetered(PoolId indexed poolId, address indexed actor, uint8 kind, uint256 scoreDelta);

    /// @notice A referred address was bound to its first-touch referrer (non-rebindable,
    ///         self-referral rejected at bind, security-review NF6).
    /// @notice Bucket 3 accrued while NO participant had an activity score, so the value was routed
    ///         to the reserve (bucket 4) instead of the reward pool. Fires on the opening trade of
    ///         essentially every launch, because the creator trades first and is score-excluded.
    ///         Operator ruling 2026-07-16 (OVERDRAW_RULING_S5 section 2). `amount` is de-scaled wei.
    event OrphanedRewardToReserve(PoolId indexed poolId, uint256 amount);

    event ReferrerBound(address indexed referred, address indexed referrer);

    /// @notice The mechanical bucket-3 accrual epoch rolled to a new index. This is the MONEY epoch
    ///         (the anti-Howey must-stake-through window), NOT the cosmetic weekly season (THE RUN):
    ///         the two are deliberately decoupled and share no clock. Rolled lazily on the first fee
    ///         event at or after the fixed 7-day accrual window expires (operator ruling 2026-07-17).
    /// @param poolId the launch whose accrual epoch advanced
    /// @param newEpoch the epoch index now receiving newly-metered activity
    /// @param windowStart the block timestamp the new accrual window is anchored at
    event EpochRolled(PoolId indexed poolId, uint256 newEpoch, uint64 windowStart);

    // --- emergency (pause-new-launches only; no fund authority, spec 3.3) ---

    /// @notice A hook instance was wired to its factory, once and one-way. Under Decision 1 (one
    ///         EIP-1167 clone per launch) this is emitted by LaunchHook.initialize() when the
    ///         TokenFactory wires the clone it just created, in the same transaction.
    event FactorySet(address indexed factory);

    event NewLaunchesPaused(address indexed guardian, uint64 autoExpiry);
    event NewLaunchesUnpaused(address indexed by);

    // --- locked economics + caps (gate round 1, 2026-11-02) ---
    event TvlCapsSet(uint256 poolCap, uint256 globalCap);
    event CrewKeySet(PoolId indexed poolId, address indexed key);
    event CrewKeyProposed(PoolId indexed poolId, address indexed current, address indexed proposed);
    event CrewSwept(PoolId indexed poolId, address indexed escrow, address indexed to, uint256 amount);
    event BuybackVaultSet(address indexed vault);
    event BuybackSwept(PoolId indexed poolId, address indexed vault, uint256 amount);
    // --- gate round 3 (2026-11-02) ---
    /// @notice The caps the guardian set hold as written until `expiry`; after it a cap below the
    ///         default reads as the default again (a raised cap stays raised).
    event TvlCapsExpiry(uint64 expiry);
    event BuybackVaultChangeQueued(address indexed current, address indexed pending, uint64 eta);
    event BuybackVaultChangeCancelled(address indexed pending);
}
