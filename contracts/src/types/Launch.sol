// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ILaunchHook} from "../interfaces/ILaunchHook.sol";

/// @notice Packed per-launch state (spec 1.3), shared by LaunchHook and its linked libraries.
/// @dev Moved verbatim out of LaunchHook in round 6b (EIP-170). Field order is the storage layout.
struct Launch {
    // --- hot path ---
    ILaunchHook.Phase phase; // uint8 under the hood: Bonding / Graduating / Graduated
    uint96 quoteRaised; // quote escrowed so far (the POL seed)
    uint128 tokensSold; // curve cursor (tokens minted along the curve)
    // --- cold params (read-only after init; NO setter, spec 3.1) ---
    uint64 launchBlock; // anti-sniper reference
    uint64 snipeWindow; // N blocks of decaying punitive fee
    uint16 tradeFeeBps; // steady-state fee (PROPOSED 100 = 1.00%, pending sim)
    uint16 snipeStartBps; // punitive fee at block 0
    uint16 perWalletCapBps; // per-wallet buy cap in the window, bps of target
    uint16 creatorAllocationBps; // disclosed pre-mint (default 0)
    uint96 graduationTarget; // quote target that triggers the flip
    uint128 targetCursor; // precomputed cursor at graduation (avoids hot-path recompute)
    // ITEM 3 (operator ruling 2026-07-16): curveSupply is STORED, never derived on read.
    // tokensSold is the curve cursor; curveSupply is the other half of that pair. Deriving it
    // (the previous draft inferred it from targetCursor) re-opens the rounding drift that the
    // conservation invariant exists to close.
    uint128 curveSupply;
    // --- creator + split ---
    address creator; // immutable beneficiary (no redirect, spec 3.1)
    address token; // the LaunchToken clone (sole-minted by this hook)
    // The QUOTE side of the pair, snapshotted at registration. Every bucket in FeeRouter is
    // denominated in this currency, so _payout needs it to know what asset to pay out in.
    // Stored rather than re-derived from a PoolKey because the claim entry points
    // (claimCreatorFee / claimRewards / sweepTreasury) take a PoolId and never see a key, and
    // _beforeInitialize deliberately does not bind a single _poolKey (one hook, many pools).
    address quoteCurrency;
    uint16[4] bucketBps; // immutable-per-launch split (spec 3.1)
    // --- curve math params (immutable) ---
    uint256 basePrice;
    uint256 slope;
}
