// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title BondingCurve
/// @notice Pure bonding-curve math: the price integral (cost to move the curve cursor) and the
///         graduation-target crossing (partial fill + refund) so no swap is ever half-curve,
///         half-AMM (security-review invariant 4: "no straddle").
/// @dev PROPOSED curve: a LINEAR price curve p(s) = basePrice + slope * s, where s is tokens
///      sold (the curve cursor). Cost to buy from s0 to s1 is the definite integral, a trapezoid.
///      This is the simplest curve that gives monotone price discovery and closed-form, exactly
///      invertible integrals (important for the exact-output path and for fuzzing conservation).
///      Named a provisional choice, NOT a lock: the curve family is an open tokenomics decision for the
///      operator + tokenomics-architect.
///
///      Grounding (Mastering Ethereum): favor closed-form, overflow-checked arithmetic; solc
///      0.8.26 reverts on overflow by default, so we lean on that rather than hand-rolling
///      SafeMath, and we keep every function pure so the fuzzer can hammer it in isolation.
library BondingCurve {
    /// @notice Fixed-point scale (SIGMA) for price parameters. basePrice and slope are expressed
    ///         in quote-wei per token, scaled by SCALE.
    ///
    /// @dev OPERATOR RULING 2026-07-16 (CURVE_RULING_AND_CHAIN_FACTS, item 2): SIGMA = 1e36,
    ///      decimal fixed point, NOT Uniswap's Q64.96. The curve integral is cleaner in decimal and
    ///      it removes a class of conversion-precision bugs at the boundary. 1e36 carries an
    ///      18-decimal token against an 18-decimal price without truncation. Where a v4 interface
    ///      forces Q64.96 (the sqrtPriceX96 at the graduation flip), convert AT that seam and keep
    ///      the curve's own math in 1e36; X96 must not leak inward.
    ///
    ///      WHY THIS CHANGED FROM 1e18 (this is the fix for the "flat curve" bug, 2026-07-16): at
    ///      1e18, _deriveCurve computed slope = (2*9*target*SCALE)/(10*S*S) = 1.8e38/1e49 = ZERO for
    ///      a realistic launch (curveSupply 1e6 ether, target 10 ether). The slope term carries ~90%
    ///      of the raise, so the "linear" curve degenerated to a FLAT price with no price discovery
    ///      at all. At 1e36 the same derivation yields slope = 1.8e7 (nonzero) and basePrice = 1e30,
    ///      the integral still lands on the target exactly, and the price multiple k stays 19.
    uint256 internal constant SCALE = 1e36;

    /// @notice Immutable-per-launch curve parameters (a subset of LaunchParams, passed pure).
    /// @param basePrice starting marginal price at s == 0, in quote-wei per token * SCALE
    /// @param slope price increase per token sold, in quote-wei per token^2 * SCALE
    struct Params {
        uint256 basePrice;
        uint256 slope;
    }

    // ----------------------------------------------------------------------------------------
    // COST INTEGRALS (the load-bearing conservation math; fuzz these, security-review inv. 1)
    // ----------------------------------------------------------------------------------------

    /// @notice Quote cost to move the cursor from `s0` tokens sold to `s1` tokens sold (s1 > s0).
    /// @dev Trapezoid area under p(s) = basePrice + slope*s from s0 to s1:
    ///        cost = basePrice*(s1-s0) + slope*(s1^2 - s0^2)/2   (all /SCALE at the end).
    ///      Uses (s1-s0)*(s1+s0) for the square difference to reduce overflow pressure vs
    ///      squaring s1 and s0 separately. Reverts on overflow (solc 0.8 checked math).
    /// @param p curve params
    /// @param s0 tokens sold before the buy
    /// @param s1 tokens sold after the buy (must be >= s0)
    /// @return cost quote-wei required
    function costToBuy(Params memory p, uint256 s0, uint256 s1) internal pure returns (uint256 cost) {
        require(s1 >= s0, "curve: s1<s0");
        uint256 dS = s1 - s0;
        uint256 linear = p.basePrice * dS; // basePrice * (s1 - s0)
        uint256 quad = (p.slope * dS * (s1 + s0)) / 2; // slope * (s1^2 - s0^2) / 2
        cost = (linear + quad) / SCALE;
    }

    /// @notice Quote returned when selling the cursor down from `s0` to `s1` (s0 > s1). Symmetric
    ///         to costToBuy (burn path); the curve buys tokens back at the same integral.
    function refundToSell(Params memory p, uint256 s0, uint256 s1) internal pure returns (uint256 refund) {
        require(s0 >= s1, "curve: s0<s1");
        // Same integral, evaluated over [s1, s0]; identical closed form.
        refund = costToBuy(p, s1, s0);
    }

    // ----------------------------------------------------------------------------------------
    // GRADUATION CROSSING (partial fill + refund; security-review invariant 4, no straddle)
    // ----------------------------------------------------------------------------------------

    // ========================================================================================
    // REVIEW-CRITICAL: the no-straddle partial fill (security-review invariant 4). No swap
    // may be priced partly on the curve and partly on the AMM; the crossing buy fills to EXACTLY
    // the target and refunds the remainder. Fuzz this against costToBuy for conservation.
    // ========================================================================================

    /// @notice Given a buy that would spend up to `quoteIn` starting at cursor `s0`, and a
    ///         graduation target expressed as a cursor position `sTarget` (the cursor at which
    ///         quoteRaised == graduationTarget), compute how many tokens are filled and how much
    ///         quote is spent WITHOUT ever crossing the target inside a single curve fill.
    /// @dev If the full quoteIn does not reach sTarget, fill normally. If it would cross, fill
    ///      EXACTLY to sTarget and report the unspent quote as a refund; the caller then flips to
    ///      graduation. This is the mechanism behind "the marginal crossing buy is partially
    ///      filled at the curve, the overflow refunded in the same call" (spec 1.4.3).
    /// @param p curve params
    /// @param s0 current cursor (tokens sold)
    /// @param sTarget cursor position corresponding to the graduation target
    /// @param quoteIn quote the buyer offered (post-fee; fee handled by the hook, not here)
    /// @return tokensOut tokens minted to the buyer on this fill
    /// @return quoteSpent quote actually consumed by the fill
    /// @return refund unspent quote to return to the buyer (0 unless the target was reached)
    /// @return reachedTarget true if this fill lands the cursor exactly at sTarget (flip trigger)
    function fillWithCrossing(Params memory p, uint256 s0, uint256 sTarget, uint256 quoteIn)
        internal
        pure
        returns (uint256 tokensOut, uint256 quoteSpent, uint256 refund, bool reachedTarget)
    {
        require(sTarget >= s0, "curve: past target");
        uint256 costToTarget = costToBuy(p, s0, sTarget);
        if (quoteIn < costToTarget) {
            // Does not reach graduation: fill as many tokens as quoteIn buys from s0.
            tokensOut = tokensForQuote(p, s0, quoteIn);
            quoteSpent = costToBuy(p, s0, s0 + tokensOut);
            // Any sub-token rounding remainder is returned so conservation holds exactly.
            refund = quoteIn - quoteSpent;
            reachedTarget = false;
        } else {
            // Reaches (and would cross) graduation: fill EXACTLY to the target, refund the rest.
            tokensOut = sTarget - s0;
            quoteSpent = costToTarget;
            refund = quoteIn - costToTarget;
            reachedTarget = true;
        }
    }

    /// @notice Largest whole-token quantity buyable with `quoteIn` starting at cursor `s0`
    ///         (inverse of costToBuy). Closed-form via the quadratic formula for the linear curve.
    /// @dev Solve basePrice*n + slope*(n^2 + 2*s0*n)/2 <= quoteIn*SCALE for the max integer n.
    ///      We derive n from the quadratic a*n^2 + b*n - c = 0 with
    ///        a = slope/2, b = basePrice + slope*s0, c = quoteIn*SCALE,
    ///      then floor. Because a discriminant sqrt is involved, we compute a candidate and
    ///      correct by at most one token to guarantee cost(n) <= quoteIn < cost(n+1). The final
    ///      correction loop is BOUNDED (at most a couple of iterations), never unbounded (gas-DoS
    ///      safe, Mastering Ethereum gas-metering).
    /// @return n max tokens buyable with quoteIn from s0
    function tokensForQuote(Params memory p, uint256 s0, uint256 quoteIn) internal pure returns (uint256 n) {
        if (quoteIn == 0) return 0;
        uint256 c = quoteIn * SCALE;
        if (p.slope == 0) {
            // Flat price: n = quoteIn*SCALE / basePrice.
            n = c / p.basePrice;
        } else {
            // a = slope/2, b = basePrice + slope*s0. n ~= (-b + sqrt(b^2 + 4*a*c)) / (2*a).
            uint256 b = p.basePrice + p.slope * s0;
            uint256 disc = b * b + 2 * p.slope * c; // b^2 + 4*(slope/2)*c
            uint256 root = _sqrt(disc);
            n = (root - b) / p.slope; // (-b + sqrt) / (2*a) with 2*a == slope
        }
        // Bounded correction so cost(n) <= quoteIn < cost(n+1). At most a few steps.
        n = _correctDown(p, s0, quoteIn, n);
    }

    /// @dev Bounded downward/upward correction (<= 3 iterations by construction for a monotone
    ///      quadratic) to fix any sqrt rounding. Never an unbounded loop.
    /// @dev Converge on the MAXIMAL n with cost(n) <= quoteIn < cost(n+1), by binary search.
    ///
    /// REWRITTEN 2026-07-16. The previous version walked at most 3 steps up and 3 down from the
    /// quadratic seed. That could not converge: `costToBuy` floors the integral to integer wei, so
    /// the curve has PLATEAUS of n that all cost the same wei, and the seed lands inside one.
    /// Measured at the realistic derived shape, a plateau is ~1e6 base units wide, so a 3-step walk
    /// missed the end by ~6 orders of magnitude and `testFuzz_tokensForQuote_inverse` failed with
    /// cost(n+1) == quote.
    ///
    /// Awarding the buyer the maximal n is SAFE, and this was mis-flagged as an economic leak in an
    /// earlier report. Every n on a plateau shares the same floor(integral / SIGMA), so the whole
    /// plateau is worth STRICTLY LESS THAN ONE WEI by construction: at the realistic shape it is
    /// ~1e-12 of a single token. It cannot breach invariant 2 (no unbacked mint) either, because
    /// costToBuy(0, supply) is unchanged across the plateau. So there is exactly one correct answer
    /// (the maximal n, which is what the documented contract asks for), not a behavioural choice.
    ///
    /// Binary search, not a linear walk: cost is monotone non-decreasing in n, so the predicate
    /// `cost(n) <= quoteIn` is monotone and bisection is exact. Bounded by construction (the window
    /// halves every step, and the expansion below doubles), so no unbounded loop reaches the swap
    /// path (Mastering Ethereum: gas metering as DoS control).
    function _correctDown(Params memory p, uint256 s0, uint256 quoteIn, uint256 n) private pure returns (uint256) {
        // lo: known affordable. hi: known UNaffordable. Establish the bracket around the seed.
        uint256 lo;
        uint256 hi;
        if (costToBuy(p, s0, s0 + n) <= quoteIn) {
            // Seed is affordable: expand upward (doubling) until it is not.
            lo = n;
            hi = n + 1;
            // 256 iterations is a hard ceiling; doubling reaches any uint256 long before that.
            for (uint256 i = 0; i < 256; ++i) {
                if (costToBuy(p, s0, s0 + hi) > quoteIn) break;
                lo = hi;
                hi = hi * 2 + 1;
            }
        } else {
            // Seed overshot: it is the unaffordable bound; 0 is always affordable (cost == 0).
            lo = 0;
            hi = n;
        }
        // Bisect: invariant is cost(lo) <= quoteIn < cost(hi), preserved every step.
        while (hi - lo > 1) {
            uint256 mid = lo + (hi - lo) / 2;
            if (costToBuy(p, s0, s0 + mid) <= quoteIn) lo = mid;
            else hi = mid;
        }
        n = lo;
        return n;
    }

    /// @notice Cursor position `sTarget` at which cumulative quote raised equals `target`.
    /// @dev Solves costToBuy(p, 0, sTarget) == target for sTarget (from a fresh curve). Reused at
    ///      init to precompute the graduation cursor once, so the hot path never recomputes it.
    function targetCursor(Params memory p, uint256 target) internal pure returns (uint256) {
        return tokensForQuote(p, 0, target);
    }

    // REMOVED 2026-07-16 (operator ruling item 4): `marginalPrice(p, s)`.
    //
    // It returned `(basePrice + slope*s) / SCALE`, de-scaling to an integer, which threw away the
    // fractional part and made the price non-monotone at realistic params (marginalPrice(999) ==
    // marginalPrice(1000) == 1). The ruling's stated rationale was that it is "a stored field that is
    // a pure function of the curve and the cursor"; in this codebase it was never stored (Launch
    // carries only basePrice/slope), so there was no second source of truth to collapse. The
    // conclusion still holds and is applied: nothing in src/ used it, and the price a caller needs is
    // the SCALED quantity `basePrice + slope*s`, computed at the point of use.
    //
    // Invariant 5 (AMM opening == curve terminal price) is served by LaunchHook._curveTerminalSqrtPriceX96,
    // which computes the terminal price from the curve at 1e36 and converts to Q64.96 only at that
    // seam. That is exactly what the ruling asks for.

    /// @notice Integer square root (Babylonian). Bounded iteration count (~ log2(x)); not unbounded.
    ///         A standard, boring helper (G12: reuse the known-correct algorithm, do not invent one).
    ///         Public so the hook can reuse it for the sqrtPriceX96 encoding at the flip.
    function sqrt(uint256 x) internal pure returns (uint256 y) {
        if (x == 0) return 0;
        uint256 z = (x + 1) / 2;
        y = x;
        while (z < y) {
            y = z;
            z = (x / z + z) / 2;
        }
    }

    /// @dev Internal alias kept for the existing call sites.
    function _sqrt(uint256 x) private pure returns (uint256) {
        return sqrt(x);
    }
}
