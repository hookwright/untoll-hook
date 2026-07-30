// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {LiquidityAmounts} from "v4-periphery/libraries/LiquidityAmounts.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";

/// @title POLMath
/// @notice The protocol-owned-liquidity seed math for the graduation flip, factored into a DEPLOYED
///         library so its (heavy) v4-periphery `LiquidityAmounts` + `TickMath` dependency does NOT
///         inline into LaunchHook's runtime bytecode.
/// @dev EIP-170 (operator-tracked): inlining `getLiquidityForAmounts` (which pulls FullMath +
///      TickMath) into the hook pushed the hook OVER the 24,576-byte runtime limit. Exposing this as
///      an `external` library function moves that bytecode into POLMath's own deployed contract; the
///      hook reaches it via a delegatecall to the linked library. Pure math, no state, no external
///      trust surface added (the library holds no funds and reads no storage). REVIEW-CRITICAL:
///      this is the POL-seed liquidity sizing (invariant 5, AMM opening == curve terminal price).
library POLMath {
    /// @notice Full-range liquidity a hook-owned POL position needs to hold (amount0, amount1) when
    ///         the pool sits at `sqrtPriceX96` (the curve terminal price).
    /// @dev `external` (not `internal`) on purpose: that is what makes Solidity deploy POLMath as a
    ///      separate contract and keep the math out of LaunchHook's bytecode. getLiquidityForAmounts
    ///      takes the MIN of the two single-sided liquidities, so the position never claims more of
    ///      either side than seeded (conservation-safe: a POL seed can only under-commit).
    function polLiquidity(uint160 sqrtPriceX96, int24 tickLower, int24 tickUpper, uint256 amount0, uint256 amount1)
        external
        pure
        returns (uint128)
    {
        return LiquidityAmounts.getLiquidityForAmounts(
            sqrtPriceX96,
            TickMath.getSqrtPriceAtTick(tickLower),
            TickMath.getSqrtPriceAtTick(tickUpper),
            amount0,
            amount1
        );
    }
}
