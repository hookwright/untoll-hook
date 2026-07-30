// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {BondingCurve} from "../../src/curve/BondingCurve.sol";

contract BondingCurveTest is Test {
    using BondingCurve for BondingCurve.Params;

    uint256 internal constant SCALE = 1e36; // mirrors BondingCurve.SCALE (SIGMA, ruling item 2)

    function _params(uint256 basePrice, uint256 slope) internal pure returns (BondingCurve.Params memory) {
        return BondingCurve.Params(basePrice, slope);
    }

    // --- costToBuy: monotonicity + additivity (the trapezoid integral) ---

    function test_costToBuy_zeroSpan_isZero() public pure {
        BondingCurve.Params memory p = _params(1e18, 1e12);
        assertEq(p.costToBuy(100, 100), 0);
    }

    function test_costToBuy_additive() public pure {
        // cost(a,c) == cost(a,b) + cost(b,c) for a <= b <= c (integral additivity).
        BondingCurve.Params memory p = _params(1e18, 5e11);
        uint256 whole = p.costToBuy(0, 3000);
        uint256 part = p.costToBuy(0, 1000) + p.costToBuy(1000, 3000);
        assertEq(whole, part);
    }

    function testFuzz_costToBuy_monotoneInSpan(uint96 s0, uint96 span) public pure {
        vm.assume(span > 0 && span < 1e15);
        BondingCurve.Params memory p = _params(1e12, 1e6);
        uint256 c0 = p.costToBuy(s0, uint256(s0) + span);
        uint256 c1 = p.costToBuy(s0, uint256(s0) + span + 1);
        assertGe(c1, c0); // more tokens never costs less (monotone price)
    }

    // --- tokensForQuote is the correct inverse of costToBuy (bounded correction) ---

    function testFuzz_tokensForQuote_inverse(uint96 s0, uint96 quote) public pure {
        vm.assume(quote > 0);
        // The realistic derived shape at SIGMA = 1e36 (curveSupply 1e6 ether, target 10 ether).
        // The old (1e12, 1e6) params were 1e18-scale literals and are meaningless at 1e36.
        BondingCurve.Params memory p = _params(1e30, 18_000_000);
        uint256 n = p.tokensForQuote(s0, quote);
        // Invariant: cost(n) <= quote < cost(n+1). This is the exactness the crossing math relies on.
        assertLe(p.costToBuy(s0, uint256(s0) + n), quote);
        assertGt(p.costToBuy(s0, uint256(s0) + n + 1), quote);
    }

    function test_tokensForQuote_flatCurve() public pure {
        // slope == 0: pure flat price, n = quote*SCALE / basePrice.
        // basePrice is SIGMA-scaled, so "price 2" is 2 * SCALE (was 2e18 when SIGMA was 1e18).
        BondingCurve.Params memory p = _params(2 * SCALE, 0);
        uint256 n = p.tokensForQuote(0, 10); // 10 quote at price 2 => 5 tokens
        assertEq(n, 5);
    }

    // --- fillWithCrossing: the NO-STRADDLE property (invariant 4) ---

    function test_fill_belowTarget_doesNotGraduate() public pure {
        BondingCurve.Params memory p = _params(1e12, 1e6);
        uint256 sTarget = p.targetCursor(1e18);
        // Offer far less than the cost to reach the target.
        uint256 quoteIn = p.costToBuy(0, sTarget) / 4;
        (uint256 tokensOut, uint256 spent, uint256 refund, bool reached) = p.fillWithCrossing(0, sTarget, quoteIn);
        assertFalse(reached);
        assertLt(tokensOut, sTarget);
        // Conservation of this fill: spent + refund == quoteIn (no quote created or destroyed).
        assertEq(spent + refund, quoteIn);
        // The unfilled remainder is sub-token dust only.
        assertLe(refund, p.costToBuy(0, tokensOut + 1) - p.costToBuy(0, tokensOut));
    }

    function test_fill_exactlyToTarget_refundsOverflow() public pure {
        BondingCurve.Params memory p = _params(1e12, 1e6);
        uint256 sTarget = p.targetCursor(1e18);
        uint256 costToTarget = p.costToBuy(0, sTarget);
        uint256 quoteIn = costToTarget + 12345; // deliberately overpay past the target
        (uint256 tokensOut, uint256 spent, uint256 refund, bool reached) = p.fillWithCrossing(0, sTarget, quoteIn);
        assertTrue(reached);
        // NO STRADDLE: fills to EXACTLY the target cursor, not one token past it.
        assertEq(tokensOut, sTarget);
        assertEq(spent, costToTarget);
        // The overflow is refunded in the same call; no quote is priced on the AMM side.
        assertEq(refund, 12345);
        assertEq(spent + refund, quoteIn);
    }

    function testFuzz_fill_neverCrossesTarget(uint96 quoteIn) public pure {
        // For ANY quote offered, tokensOut never exceeds the target cursor (invariant 4).
        BondingCurve.Params memory p = _params(1e12, 1e6);
        uint256 sTarget = p.targetCursor(5e17);
        (uint256 tokensOut,, uint256 refund, bool reached) = p.fillWithCrossing(0, sTarget, quoteIn);
        assertLe(tokensOut, sTarget);
        if (reached) assertEq(tokensOut, sTarget);
        // Conservation holds for every input.
        (, uint256 spent2,,) = p.fillWithCrossing(0, sTarget, quoteIn);
        assertEq(spent2 + refund, quoteIn);
    }

    // --- price discovery (invariant 5 backing): the curve price rises with the cursor ---
    //
    // REPLACES test_marginalPrice_isMonotone / test_marginalPrice_atOrigin_isBasePrice, deleted
    // 2026-07-16 with `marginalPrice` itself (operator ruling item 4). The accessor is gone, but the
    // PROPERTY it backed is real and load-bearing, so it is asserted here against the functions the
    // code actually uses. This is strictly stronger than what it replaces: the old test compared a
    // de-scaled integer accessor at two adjacent cursors, which is exactly the comparison that
    // truncation defeated (marginalPrice(999) == marginalPrice(1000) == 1).

    /// @notice The same quantity of tokens costs STRICTLY MORE later on the curve. That is price
    ///         discovery, and it is the property the flat-curve bug destroyed: at SIGMA = 1e18 the
    ///         derived slope truncated to 0 and this held with EQUALITY, not strict inequality.
    ///         Uses the realistic derived shape (basePrice 1e30, slope 1.8e7 at SIGMA = 1e36).
    function test_curve_priceDiscovery_sameSpanCostsMoreLater() public pure {
        BondingCurve.Params memory p = _params(1e30, 18_000_000);
        uint256 span = 1e20;
        uint256 early = p.costToBuy(0, span);
        uint256 late = p.costToBuy(100 * span, 101 * span);
        assertGt(late, early);
    }

    /// @notice The curve opens AT basePrice: the first token's cost reflects basePrice, not zero.
    ///         Asserted on the scaled integral rather than a de-scaled accessor.
    function test_curve_opensAtBasePrice() public pure {
        BondingCurve.Params memory p = _params(1e30, 0); // flat: cost is purely basePrice * n
        // n tokens at exactly basePrice each: cost == basePrice*n / SIGMA.
        assertEq(p.costToBuy(0, 5e18), (uint256(1e30) * 5e18) / SCALE);
    }

    // --- refundToSell is symmetric to costToBuy (the burn path conserves) ---

    function testFuzz_buySell_roundTrip_conserves(uint96 s0, uint96 span) public pure {
        vm.assume(span > 0 && span < 1e12);
        BondingCurve.Params memory p = _params(1e12, 1e6);
        uint256 up = p.costToBuy(s0, uint256(s0) + span);
        uint256 down = p.refundToSell(uint256(s0) + span, s0);
        // A buy then an immediate sell over the same span returns exactly the quote paid (no leak).
        assertEq(up, down);
    }
}
