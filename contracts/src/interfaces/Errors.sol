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
    error InvalidHookToken(); // setHookToken target has no code or does not answer isActive()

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

    // --- locked economics + caps (gate round 1, 2026-11-02) ---
    error FeeNotLocked(); // a launch passed a fee rate other than the hook's locked curve rate
    error TvlCapExceeded(); // a bonding buy would push escrowed quote over the per-pool or global cap
    error CapAboveHardLimit(); // a cap setter tried to exceed the hard ceiling constant
    error NotCrewKey(); // only the pool's registered crew key may sweep or rotate the crew bucket
    error VaultNotSet(); // the buyback vault has not been set by the protocol
    // --- gate round 3 (2026-11-02) ---
    error QuoteDecimalsUnsupported(); // a quote currency whose decimals() is unreadable or above 18
    error NoPendingVault(); // no buyback vault change is queued
    error VaultChangeNotReady(); // the 48-hour buyback vault delay has not elapsed
    error CurveSlopeRoundsToZero(); // F7: target too small for the sellable supply at SCALE 1e36, refused at init
    error NoPendingCrewKey(); // S3-4: acceptCrewKey called by an address that is not the proposed key
    error GraduatedPartialFill(); // a graduated swap whose fee is taken up front did not fill in full (round 4)
}
