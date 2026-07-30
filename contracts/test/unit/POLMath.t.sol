// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {POLMath} from "../../src/curve/POLMath.sol";
import {LiquidityAmounts} from "v4-periphery/libraries/LiquidityAmounts.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";

contract POLMathTest is Test {
    int24 internal constant SPACING = 60;

    /// The library must equal the v4 periphery reference exactly, and produce real (nonzero) liquidity
    /// for a balanced full-range seed at price 1.
    function test_polLiquidity_matchesPeriphery_andNonzero() public pure {
        uint160 sqrtP = TickMath.getSqrtPriceAtTick(0); // price ~1.0
        int24 lo = TickMath.minUsableTick(SPACING);
        int24 hi = TickMath.maxUsableTick(SPACING);
        uint256 amt0 = 1_000 ether;
        uint256 amt1 = 1_000 ether;

        uint128 got = POLMath.polLiquidity(sqrtP, lo, hi, amt0, amt1);
        uint128 want = LiquidityAmounts.getLiquidityForAmounts(
            sqrtP, TickMath.getSqrtPriceAtTick(lo), TickMath.getSqrtPriceAtTick(hi), amt0, amt1
        );
        assertEq(got, want, "POLMath must match v4 periphery LiquidityAmounts exactly");
        assertGt(got, 0, "a real full-range seed must produce nonzero liquidity");
    }

    /// Conservation-safe: getLiquidityForAmounts takes the MIN of the two single-sided liquidities, so
    /// the sized liquidity never requires MORE of either side than was seeded. We assert the sized
    /// liquidity is bounded by BOTH single-sided liquidities at a non-degenerate interior price.
    function testFuzz_polLiquidity_isMinOfBothSides(uint96 a0, uint96 a1) public pure {
        uint256 amt0 = uint256(a0) + 1;
        uint256 amt1 = uint256(a1) + 1;
        // interior price so both sides bind (tick 0 == price 1, well inside the full range)
        uint160 sqrtP = TickMath.getSqrtPriceAtTick(0);
        uint160 lo = TickMath.getSqrtPriceAtTick(TickMath.minUsableTick(SPACING));
        uint160 hi = TickMath.getSqrtPriceAtTick(TickMath.maxUsableTick(SPACING));

        uint128 sized =
            POLMath.polLiquidity(sqrtP, TickMath.minUsableTick(SPACING), TickMath.maxUsableTick(SPACING), amt0, amt1);
        uint128 liq0 = LiquidityAmounts.getLiquidityForAmount0(sqrtP, hi, amt0);
        uint128 liq1 = LiquidityAmounts.getLiquidityForAmount1(lo, sqrtP, amt1);
        assertLe(sized, liq0, "sized liquidity cannot exceed the amount0-implied liquidity");
        assertLe(sized, liq1, "sized liquidity cannot exceed the amount1-implied liquidity");
    }
}
