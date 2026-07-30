// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title FeeSink
/// @notice The canonical sink interface for the OPTIONAL fourth bucket (buy-and-burn under
///         Model B). Canonical name: `FeeSink`.
/// @dev The router NEVER calls a sink on the swap hot path (accrue-only, spec 1.8 NF1). A
///      sink is pulled by the treasury sweep path, and the destination is set-once-then-frozen
///      (security-review H1). Under Model A this interface is authored but not wired: bucket 4
///      weight is 0 and no FeeSink is deployed live.
interface FeeSink {
    /// @notice Deposit a fee-asset amount for the sink to consume (e.g. buy-and-burn).
    /// @dev Called ONLY by the authorized router/treasury sweep, never by the swap path. A
    ///      revert here must fall back to treasury for that tx only and emit SinkFallback;
    ///      it must never brick the unlock callback (H1). The caller gas-caps this call.
    /// @param feeAsset the currency being deposited (address(0) for native)
    /// @param amount the amount deposited
    function deposit(address feeAsset, uint256 amount) external payable;
}

/// @title TreasurySink
/// @notice The Model A / no-buyback default destination for bucket 1 (and the fallback for
///         bucket 4). Canonical name: `TreasurySink`.
/// @dev A treasury is a pull recipient. It has NO admin path into POL, curve reserves, the
///      reward pool, or the creator accrual (spec 3.1). It receives only its accrued bucket-1
///      share (plus deterministic rounding dust) via the pull-based sweep.
interface TreasurySink {
    /// @notice Receive a treasury-bucket sweep of the fee asset.
    function onTreasuryFee(address feeAsset, uint256 amount) external payable;
}

/// @title BuyAndBurnSink
/// @notice The Model B buy-and-burn implementation of `FeeSink` (bucket 4). AUTHORED here as
///         an interface, NOT wired live under Model A (manifest lock: Model A first). Canonical
///         name: `BuyAndBurnSink`.
/// @dev The concrete impl (destination set-once-then-frozen, slippage-bounded, fixed-fee-value
///      burn per security-review M3) is a Model B / post-audit / post-legal deliverable owned by
///      tokenomics-architect. This suite only guarantees it CAN route here and never depends on
///      it existing.
interface BuyAndBurnSink is FeeSink {
    /// @notice The frozen burn destination (verifiable on-chain that it cannot be redirected).
    function burnDestination() external view returns (address);

    /// @notice True once the destination is set and frozen (no further setter, H1).
    function isFrozen() external view returns (bool);
}
