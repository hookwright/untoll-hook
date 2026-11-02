// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId} from "v4-core/types/PoolId.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {ILaunchHook} from "../interfaces/ILaunchHook.sol";
import {LaunchHookEvents} from "../interfaces/Events.sol";
import {LaunchToken} from "../token/LaunchToken.sol";
import {Launch} from "../types/Launch.sol";
import {BondingCurve} from "./BondingCurve.sol";
import {LaunchMath} from "./LaunchMath.sol";

/// @title LaunchInitLib
/// @notice The parameter snapshot of LaunchHook.registerLaunch (round 6b, EIP-170): every write of
///         the per-launch immutable fields, the curve derivation, the disclosed pre-mint, the
///         LaunchInitialized event and the terminal price handed to the factory. Bodies verbatim.
/// @dev Called by DELEGATECALL from registerLaunch AFTER every check (factory, pause, existence,
///      canLaunch, locked split, locked fee) and after the cap reads, so the order of external calls
///      (canLaunch, quote decimals, then mint) is unchanged. msg.sender, storage and the event
///      emitter are the hook's. This is still the ONLY write of these fields, ever (spec 3.1).
library LaunchInitLib {
    uint256 internal constant BPS_DENOMINATOR = 10_000;

    /// @param lockedFeeBps LaunchHook.CURVE_FEE_BPS (the stored value is always the constant).
    /// @param lockedSplit  [PROTOCOL_BPS, CREATOR_BPS, CREW_BPS, BUYBACK_BPS] from the hook.
    /// @param target       graduationTarget already bounded by poolCap in the hook.
    /// @param launchBlock  the hook's _blockNumber() (L2 height, not the L1 estimate).
    function snapshot(
        Launch storage L,
        PoolId poolId,
        PoolKey calldata key,
        address token,
        address quoteCurrency,
        ILaunchHook.LaunchParams calldata params,
        uint96 target,
        uint64 launchBlock,
        uint16 lockedFeeBps,
        uint16[4] memory lockedSplit
    ) external returns (uint160 terminalSqrtPriceX96) {
        L.phase = ILaunchHook.Phase.Bonding;
        L.creator = params.creator;
        L.token = token;
        L.quoteCurrency = quoteCurrency;
        L.graduationTarget = target;
        L.tradeFeeBps = lockedFeeBps;
        L.snipeWindow = params.snipeWindow;
        L.perWalletCapBps = params.perWalletCapBps;
        L.creatorAllocationBps = params.creatorAllocationBps;
        L.launchBlock = launchBlock;
        L.bucketBps = lockedSplit;
        L.curveSupply = params.curveSupply; // ITEM 3: stored, not derived
        (L.basePrice, L.slope) = LaunchMath.deriveCurve(params.curveSupply, target);
        L.targetCursor =
            uint128(BondingCurve.targetCursor(BondingCurve.Params(L.basePrice, L.slope), target));
        // ITEM 5: snipeStartBps is DERIVED from k over the sellable range, never an input.
        L.snipeStartBps = uint16(LaunchMath.deriveSnipeStartBps(L.basePrice, L.slope, L.targetCursor));

        // Disclosed pre-mint (never silent): mint the creator allocation now, counted in supply.
        if (params.creatorAllocationBps > 0) {
            uint256 alloc = (uint256(params.curveSupply) * params.creatorAllocationBps) / BPS_DENOMINATOR;
            LaunchToken(token).mint(params.creator, alloc);
        }

        emit LaunchHookEvents.LaunchInitialized(poolId, token, params.creator, target, params.creatorAllocationBps);

        // H2 / invariant 5: the price the factory must initialize the pool at (curve terminal).
        terminalSqrtPriceX96 = LaunchMath.curveTerminalSqrtPriceX96(
            L.basePrice, L.slope, L.targetCursor, Currency.unwrap(key.currency0) == token
        );
    }
}
