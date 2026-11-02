// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TickMath} from "v4-core/libraries/TickMath.sol";
import {SwapMath} from "v4-core/libraries/SwapMath.sol";
import {ProtocolFeeLibrary} from "v4-core/libraries/ProtocolFeeLibrary.sol";
import {BondingCurve} from "./BondingCurve.sol";
import {LaunchHookErrors} from "../interfaces/Errors.sol";

/// @title LaunchMath
/// @notice The hook's pure launch math, deployed as a LINKED library (every entry point is
///         `public`), so the bytecode lives here and not in LaunchHook (EIP-170, round 6).
/// @dev Moved verbatim from LaunchHook (_deriveCurve, _sellableSupply, _deriveSnipeStartBps,
///      _curveTerminalSqrtPriceX96, _ammCapacity). Same expressions, same order of operations,
///      same reverts; LaunchHook keeps thin internal wrappers so every caller is unchanged.
///      Pure functions only: no storage, no msg.sender, nothing that a delegatecall could change.
library LaunchMath {
    using ProtocolFeeLibrary for uint24;
    using ProtocolFeeLibrary for uint16;

    uint256 internal constant BPS_DENOMINATOR = 10_000;
    /// @dev The POL token reserve held back from the curve (LaunchHook.POL_RESERVE_BPS reads this).
    uint256 internal constant POL_RESERVE_BPS = 3500;

    /// @notice See LaunchHook._sellableSupply.
    function sellableSupply(uint128 curveSupply) public pure returns (uint256) {
        return (uint256(curveSupply) * (BPS_DENOMINATOR - POL_RESERVE_BPS)) / BPS_DENOMINATOR;
    }

    /// @notice See LaunchHook._deriveCurve (the full derivation notes live there).
    function deriveCurve(uint128 curveSupply, uint96 graduationTarget)
        public
        pure
        returns (uint256 basePrice, uint256 slope)
    {
        uint256 S = sellableSupply(curveSupply);
        if (S == 0) revert LaunchHookErrors.InvalidCurveParams();
        uint256 targetScaled = uint256(graduationTarget) * BondingCurve.SCALE;
        slope = (2 * 9 * targetScaled) / (10 * S * S);
        if (slope == 0) revert LaunchHookErrors.CurveSlopeRoundsToZero();
        basePrice = (targetScaled - (slope * S * S) / 2) / S;
    }

    /// @notice See LaunchHook._deriveSnipeStartBps.
    function deriveSnipeStartBps(uint256 basePrice, uint256 slope, uint256 sellable) public pure returns (uint256) {
        if (basePrice == 0) return BPS_DENOMINATOR - 1;
        uint256 pTerminal = basePrice + slope * sellable;
        if (pTerminal <= basePrice) return 0;
        return (BPS_DENOMINATOR * (pTerminal - basePrice)) / pTerminal;
    }

    /// @notice See LaunchHook._curveTerminalSqrtPriceX96 (the X96 seam).
    function curveTerminalSqrtPriceX96(uint256 basePrice, uint256 slope, uint128 targetCursor, bool tokenIsCurrency0)
        public
        pure
        returns (uint160)
    {
        uint256 ratioX36 = basePrice + slope * uint256(targetCursor);
        uint256 inner =
            tokenIsCurrency0 ? (ratioX36 << 96) / BondingCurve.SCALE : (BondingCurve.SCALE << 96) / ratioX36;
        return uint160(BondingCurve.sqrt(inner << 96));
    }

    /// @notice See LaunchHook._ammCapacity. Slot0 and liquidity are read by the hook and passed in.
    function ammCapacity(
        uint160 p,
        uint128 liq,
        uint24 protocolFee,
        uint24 lpFee,
        bool z,
        uint160 lim,
        int24 tickSpacing,
        uint256 x
    ) public pure returns (uint256) {
        uint160 bound = z
            ? TickMath.getSqrtPriceAtTick(TickMath.minUsableTick(tickSpacing))
            : TickMath.getSqrtPriceAtTick(TickMath.maxUsableTick(tickSpacing));
        uint160 target = z ? (lim > bound ? lim : bound) : (lim < bound ? lim : bound);
        if (z ? target >= p : target <= p) return 0;
        uint16 pf = z ? protocolFee.getZeroForOneFee() : protocolFee.getOneForZeroFee();
        uint24 swapFee = pf == 0 ? lpFee : pf.calculateSwapFee(lpFee);
        (, uint256 amtIn,, uint256 feeAmt) = SwapMath.computeSwapStep(p, target, liq, -int256(x), swapFee);
        return amtIn + feeAmt;
    }
}
