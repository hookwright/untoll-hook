// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title IHookToken
/// @notice The launch-priority / fee-discount / staking read for the OPTIONAL platform token
///         (HOOK), behind an interface so Model A ships with NO platform token. Canonical name
///        : `IHookToken`.
/// @dev Under Model A the hook holds a zero (unset) `IHookToken` and every read returns the
///      "no token" answer (see NoHookToken below), so no discount, no multiplier, no gate reads
///      against a token that does not exist. Model B deploys a real HOOK that implements this and
///      the operator wires it in (a config + deploy, not a re-architecture, per handoff Section 3).
interface IHookToken {
    /// @notice True if a platform token is live (false under Model A).
    function isActive() external view returns (bool);

    /// @notice The staking-derived reward multiplier for `who` on `poolId`, scaled 1e4 (10_000
    ///         == 1.0x). MUST be time-weighted / must-stake-through so a flash-stake at epoch
    ///         close captures nothing (security-review NF4). Under Model A returns 10_000 (1.0x).
    /// @dev The stake economics (lock duration, time-weighting) are tokenomics-architect's; this
    ///      interface only fixes the read shape the hook consumes.
    function stakeMultiplierBps(bytes32 poolId, address who) external view returns (uint256);

    /// @notice The trade-fee discount in bps for `who` (0 under Model A). The hook applies this
    ///         only on the fee it charges; it can never make the fee negative.
    function feeDiscountBps(address who) external view returns (uint256);

    /// @notice A minimum-reputation / priority gate read for launch eligibility (Model B). Under
    ///         Model A returns true (no gate). A creator-reputation gate is the one place
    ///         neutrality is traded for anti-rug brand (spec Rank 5), operator-owned.
    function canLaunch(address creator) external view returns (bool);
}
