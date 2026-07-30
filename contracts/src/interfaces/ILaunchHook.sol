// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {PoolId} from "v4-core/types/PoolId.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";

/// @title ILaunchHook
/// @notice The external surface of the LaunchHook singleton (one deployment serves unlimited
///         pools; all per-launch state keyed by PoolId, spec 1.1). Also the home of the shared
///         types the factory and fee router reference.
/// @dev This is an
///      interface, not a frozen ABI.
interface ILaunchHook {
    // ----------------------------------------------------------------------------------------
    // Phase machine (spec 1.3): a three-state machine, not a bool, so the transient Graduating
    // state is a first-class, testable value (that is where funds move during the flip).
    // ----------------------------------------------------------------------------------------
    enum Phase {
        Bonding, // 0: curve-priced, sole-minter fair launch, anti-sniper active
        Graduating, // 1: TRANSIENT, all-entry-point guard armed, POL being seeded atomically
        Graduated // 2: curve OFF, fee-splitter ON (hook stays attached forever)
    }

    // ----------------------------------------------------------------------------------------
    // Participation activity kinds (spec 1.8 bucket 3). Metered on-chain events only.
    // ----------------------------------------------------------------------------------------
    enum ActivityKind {
        Launch, // 0
        Trade, // 1: bonding or graduated (creator OWN-pool volume excluded, NF2)
        LP, // 2: post-graduation, in-range, metered duration only
        Refer // 3: first-touch bound
    }

    // ----------------------------------------------------------------------------------------
    // Per-launch config, snapshotted at init and IMMUTABLE for the life of the launch (spec 3.1:
    // no setter on the value-bearing path). Packed for gas and audit legibility (spec 1.3).
    // ----------------------------------------------------------------------------------------
    struct LaunchParams {
        address creator; // immutable beneficiary of bucket 2 (no redirect, spec 3.1)
        uint96 graduationTarget; // quote target that triggers the flip
        uint128 curveSupply; // total tokens the curve can mint before graduation
        uint64 snipeWindow; // N blocks of decaying punitive fee
        uint16 tradeFeeBps; // steady-state fee (PROPOSED 100 = 1.00%, pending sim)
        uint16 snipeStartBps; // punitive fee at block 0, decays to tradeFeeBps
        uint16 perWalletCapBps; // max single-wallet buy in snipeWindow, bps of target
        uint16 creatorAllocationBps; // disclosed pre-mint, default 0, never silent (spec 1.6)
        // The four-bucket split, snapshotted here so no key can re-weight a live launch (3.1).
        // PROPOSED 3500/3000/2500/1000 (ops/creator/participation/buyback), operator signs
        // after the sustainability sim. Under Model A bucketBps[3] (buyback) is 0.
        uint16[4] bucketBps; // MUST sum to 10_000
    }

    // ----------------------------------------------------------------------------------------
    // Views (the machine-readable safety surface, spec 1.9).
    // ----------------------------------------------------------------------------------------

    /// @notice The current phase of a launch (Bonding / Graduating / Graduated).
    function phaseOf(PoolId poolId) external view returns (Phase);

    /// @notice Bonding-progress read: quote raised so far and the target (for the UI curve).
    function progressOf(PoolId poolId) external view returns (uint256 quoteRaised, uint256 graduationTarget);

    /// @notice The immutable creator/beneficiary bound at init.
    function creatorOf(PoolId poolId) external view returns (address);

    /// @notice Creator-cut claimable now (bucket 2 accrual minus already claimed).
    function claimableCreatorFee(PoolId poolId) external view returns (uint256);

    /// @notice Participation reward claimable for `who` in `epochIndex` (bucket 3, pull-based).
    function claimableRewards(PoolId poolId, address who, uint256 epochIndex) external view returns (uint256);

    /// @notice The current reward epoch index for a pool (the UI reads this to know which epochs
    ///         a user may still claim; epoch 0 is the default until an epoch-advance trigger fires).
    function currentEpoch(PoolId poolId) external view returns (uint256);

    // ----------------------------------------------------------------------------------------
    // Pull-based claims (spec 1.8 / 3.1: pull-over-push, no admin drain, no push on swap path).
    // ----------------------------------------------------------------------------------------

    /// @notice The creator pulls their accrued perpetual cut. O(1), no loop, no push on swap.
    function claimCreatorFee(PoolId poolId) external;

    /// @notice A participant pulls their accrued active-participation rewards for a specific epoch.
    ///         O(1) per epoch; the caller can claim any past epoch they had activity in (L3).
    function claimRewards(PoolId poolId, uint256 epochIndex) external;

    /// @notice Convenience: claim a bounded RANGE of epochs [fromEpoch, toEpoch] in one tx. The
    ///         caller bounds the range, so this is never an unbounded loop (gas-DoS safe, inv.20).
    function claimRewardsRange(PoolId poolId, uint256 fromEpoch, uint256 toEpoch) external;

    /// @notice Anyone may trigger a treasury sweep of bucket-1 accrual to the treasury address.
    function sweepTreasury(PoolId poolId) external;

    // ----------------------------------------------------------------------------------------
    // Factory-only registration (spec 1.1: TokenFactory registers a launch atomically at init).
    // ----------------------------------------------------------------------------------------

    /// @notice Register a launch's params. Callable ONLY by the TokenFactory, ONLY once per pool.
    /// @dev The hook is the sole minter of the launch token (spec 1.6); the factory wires that
    ///      relationship in the same CREATE2 one-call.
    /// @return terminalSqrtPriceX96 the curve's TERMINAL marginal price in the pool's sorted
    ///         orientation. The factory MUST initialize the v4 pool at this price, which is why
    ///         registration runs before initialization: the bonding phase never moves slot0, so the
    ///         pool is already at the curve terminal price when the graduation flip seeds POL
    ///         (invariant 5, AMM opening price == curve terminal price, holds by construction).
    function registerLaunch(PoolKey calldata key, address token, LaunchParams calldata params)
        external
        returns (uint160 terminalSqrtPriceX96);
}
