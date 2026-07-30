// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title LaunchHookErrors
/// @notice Canonical custom errors for the suite. Custom errors over require-strings for
///         gas and for a stable machine-readable failure surface.
library LaunchHookErrors {
    // --- access / phase ---
    error NotPoolManager();
    error NotFactory();
    error NotHook();
    error LaunchAlreadyExists();
    error LaunchNotFound();
    error WrongPhase(); // caller hit an entry point invalid for the current phase

    // --- flip / graduation guard ---
    error ReentrantDuringFlip(); // an external entry hit the all-entry-point Graduating guard
    error ReentrantSteadyState(); // steady-state Graduated splitter reentrancy guard tripped
    error ExternalLiquidityLocked(); // external LP add/remove blocked during bonding/flip

    // --- config validation (set once at init, fail-safe defaults) ---
    error InvalidBucketSplit(); // bucketBps must sum to 10_000
    error InvalidGraduationTarget();
    error InvalidCurveParams();
    error InvalidCreatorAllocation();
    error ZeroAddress();

    // --- anti-sniper ---
    error PerWalletCapExceeded();

    // --- token ---
    error MintNotAuthorized(); // only the hook may mint; renounced at graduation
    error MintRenounced();
    error AlreadyInitialized();

    // --- sink / freeze ---
    error SinkAlreadyFrozen(); // destination is set-once-then-frozen (H1)

    // --- referral ---
    error SelfReferral();
    error AlreadyReferred();

    // --- pause ---
    error NewLaunchesArePaused();
    error PauseNotExpired();
    error NotAuthorizedToUnpause();

    // --- claims ---
    /// @notice A reward claim would pay out more than the epoch ever took in. MUST be unreachable:
    ///         the accRewardPerShare/rewardDebt accumulator makes overdraw structurally impossible.
    ///         Asserted anyway (operator ruling 2026-07-16): the property used to live in a comment
    ///         and nothing enforced it, which is exactly how a ~74% overdraw survived two green
    ///         reports. If this ever fires, fail closed rather than pay out money we never took in.
    error RewardOverdraw();
    error NothingToClaim();
    error NotBeneficiary();
}
