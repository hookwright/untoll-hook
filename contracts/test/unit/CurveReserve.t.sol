// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {HookTestBase} from "../integration/HookTestBase.sol";
import {BondingCurve} from "../../src/curve/BondingCurve.sol";
import {LaunchHookErrors} from "../../src/interfaces/Errors.sol";

contract CurveReserveTest is HookTestBase {
    using BondingCurve for BondingCurve.Params;

    // ------------------------------------------------------------------------------------------
    // 1. The locked constant and the sellable split
    // ------------------------------------------------------------------------------------------

    function test_polReserveBps_isLockedAt3500() public view {
        assertEq(hook.exposed_polReserveBps(), 3500, "POL_RESERVE_BPS is operator-signed at 35%");
        assertEq(hook.exposed_bpsDenominator(), 10_000);
    }

    function test_sellableSupply_isSixtyFivePercentOfCurveSupply() public view {
        uint128 supply = 1_000_000 ether;
        assertEq(hook.exposed_sellableSupply(supply), 650_000 ether, "sellable must be 65% of supply");
    }

    /// The reserve is what the flip pairs against the escrowed quote. It must be strictly positive,
    /// which is exactly what was NOT true before this change (sellable == curveSupply, reserve == 0).
    function test_reserveIsStrictlyPositive_andWasZeroBefore() public view {
        uint128 supply = 1_000_000 ether;
        uint256 sellable = hook.exposed_sellableSupply(supply);
        assertLt(sellable, supply, "the curve must not be allowed to sell the whole supply");
        assertEq(supply - sellable, 350_000 ether, "the reserve is the 35% complement");
    }

    // ------------------------------------------------------------------------------------------
    // 2. THE HEADLINE CLAIM: the reserve does NOT change how much quote graduates a token
    // ------------------------------------------------------------------------------------------

    /// @notice The graduation cursor lands at the sellable supply, and the curve integral from 0 to
    ///         that cursor equals `graduationTarget` (to the documented one-wei floor tolerance).
    ///         So the same quote graduates the token as before the reserve landed; it simply buys
    ///         65% as many tokens.
    function _assertTargetInvariant(uint128 supply, uint96 target) internal view {
        (uint256 basePrice, uint256 slope) = hook.exposed_deriveCurve(supply, target);
        uint256 sellable = hook.exposed_sellableSupply(supply);
        BondingCurve.Params memory p = BondingCurve.Params(basePrice, slope);

        // The cursor at which the raise hits the target is the sellable supply, not curveSupply.
        uint256 cursor = p.targetCursor(target);
        // 0.1% tolerance. TIGHTENED 2026-07-20 from 1% after the slope-flooring fix: basePrice is now
        // solved as the exact remainder of the floored slope, so the cursor lands on the sellable
        // supply to within the inverse-rounding of tokensForQuote (a few tokens), not the ~1% the
        // coarse slope used to drift. The old 1% bound was too loose: it passed a curve whose
        // effective reserve had already crossed below the balance point (real delta 1.117% at the
        // counterexample pinned in test_graduationCursor_exactAtCounterexample).
        assertApproxEqRel(cursor, sellable, 1e15, "graduation cursor must land at the sellable supply");
        assertLt(cursor, supply, "graduation cursor must stay strictly inside curveSupply");

        // The integral over the sellable range IS the target. costToBuy floors to integer wei, so the
        // documented tolerance is one wei under, never over.
        uint256 raised = p.costToBuy(0, cursor);
        assertLe(raised, uint256(target), "the curve must never raise MORE than the target");
        assertGe(raised + 1, uint256(target), "the curve must raise the target to within one wei");
    }

    function test_graduationTargetUnchangedByReserve_realisticShape() public view {
        _assertTargetInvariant(1_000_000 ether, 10 ether);
    }

    function test_graduationTargetUnchangedByReserve_acrossShapes() public view {
        _assertTargetInvariant(1_000_000 ether, 1 ether);
        _assertTargetInvariant(1_000_000 ether, 100 ether);
        _assertTargetInvariant(10_000_000 ether, 10 ether);
        _assertTargetInvariant(100_000 ether, 5 ether);
    }

    function testFuzz_graduationTargetUnchangedByReserve(uint128 supply, uint96 target) public view {
        // EXTENDED 2026-07-20: supply ceiling raised 1e8 -> 1e9 ether so the fuzzer actually reaches
        // the 1e9-token region (the pump.fun-standard launch size) where the old derivation stranded
        // quote below the balance point. The previous 1e8 bound stopped exactly at the edge of the
        // dangerous region and never entered it. Target floor is 1 ether so slope stays >= 4 (nonzero)
        // across the whole box; the slope==0 corner is a revert now and is covered by
        // test_flatCurveParams_areRejected.
        supply = uint128(bound(uint256(supply), 100_000 ether, 1_000_000_000 ether));
        target = uint96(bound(uint256(target), 1 ether, 1_000 ether));
        _assertTargetInvariant(supply, target);
    }

    /// @notice REGRESSION for the slope-flooring defect (diagnosed 2026-07-20). This is the exact
    ///         bounded counterexample the fuzzer surfaced: 99.54M tokens against a 0.1 ETH target,
    ///         where the floored slope (42, from an exact 42.9968) walked the cursor 1.117% past the
    ///         sellable supply against the old 1% tolerance, landing the effective reserve at 34.274%,
    ///         below the 34.483% balance point. With basePrice solved from the floored slope the cursor
    ///         lands on the sellable supply exactly.
    function test_graduationCursor_exactAtCounterexample() public view {
        uint128 supply = 99_541_678_241_304_704_241_778_394; // bounded supply from the failure
        uint96 target = 100_000_000_000_000_002; // 0.1 ETH + 2 wei, the bounded target
        (uint256 basePrice, uint256 slope) = hook.exposed_deriveCurve(supply, target);
        uint256 sellable = hook.exposed_sellableSupply(supply);
        BondingCurve.Params memory p = BondingCurve.Params(basePrice, slope);
        uint256 cursor = p.targetCursor(target);
        // Was 1.1168775982% off. Assert it now lands within 1e-6 of the sellable supply.
        assertApproxEqRel(cursor, sellable, 1e12, "cursor must land on sellable at the counterexample");
    }

    /// @notice The flat-curve degenerate shapes (slope floors to zero) are now REJECTED at derivation,
    ///         instead of silently deploying a launch that can never graduate and has no anti-sniper
    ///         fee. 1e9 tokens / 0.1 ETH and 1e10 tokens / 1 ETH both floor slope to zero.
    function test_flatCurveParams_areRejected() public {
        vm.expectRevert(LaunchHookErrors.CurveSlopeRoundsToZero.selector);
        hook.exposed_deriveCurve(1_000_000_000 ether, 0.1 ether);

        vm.expectRevert(LaunchHookErrors.CurveSlopeRoundsToZero.selector);
        hook.exposed_deriveCurve(10_000_000_000 ether, 1 ether);
    }

    /// @notice At a realistic 1e9-token launch with a sane target, the reserve valued at the terminal
    ///         price must cover the raise. This shape (reserve 33.03% under the old code) is exactly
    ///         the one the fix rescues; before it, this assertion failed.
    function test_reserveCoversRaise_atBillionSupply() public view {
        uint128 supply = 1_000_000_000 ether;
        uint96 target = 5 ether;
        (uint256 basePrice, uint256 slope) = hook.exposed_deriveCurve(supply, target);
        uint256 sellable = hook.exposed_sellableSupply(supply);
        uint256 reserve = uint256(supply) - sellable;
        uint256 pTerminalX36 = basePrice + slope * sellable;
        uint256 reserveValue = (reserve * pTerminalX36) / BondingCurve.SCALE;
        assertGe(reserveValue, uint256(target), "reserve must cover the raise at 1e9 supply");
    }

    // ------------------------------------------------------------------------------------------
    // 3. k == 19 is preserved exactly (k is 1.9/0.1, independent of the supply solved over)
    // ------------------------------------------------------------------------------------------

    function _assertKIs19(uint128 supply, uint96 target) internal view {
        (uint256 basePrice, uint256 slope) = hook.exposed_deriveCurve(supply, target);
        uint256 sellable = hook.exposed_sellableSupply(supply);
        uint256 pTerminal = basePrice + slope * sellable;

        assertGt(basePrice, 0, "basePrice must never floor to zero (L2)");
        assertGt(slope, 0, "slope must never floor to zero (the flat-curve bug)");
        assertApproxEqRel(pTerminal, 19 * basePrice, 1e12, "k must still be 19 after the reserve");

        // And the anti-sniper start, which is 10000 * (1 - 1/k), must still read 9473 bps.
        assertEq(
            hook.exposed_deriveSnipeStartBps(basePrice, slope, sellable),
            9473,
            "snipeStartBps must still be 10000*18/19"
        );
    }

    function test_priceMultipleK_isStill19() public view {
        _assertKIs19(1_000_000 ether, 10 ether);
        _assertKIs19(10_000_000 ether, 100 ether);
        _assertKIs19(100_000 ether, 1 ether);
    }

    // ------------------------------------------------------------------------------------------
    // 4. The reserve is on the SAFE side of the balance point
    // ------------------------------------------------------------------------------------------

    /// @notice At the terminal price the reserved tokens must be worth at least the whole raise, or
    ///         the token side binds the full-range add and the un-consumed escrowed quote is stranded
    ///         as hook-held ERC-6909 claims with NO withdrawal path anywhere in the contract, i.e.
    ///         permanently locked. The balance point is R = (k+1)/(3k+1) = 1/2.9 = 34.48% at k == 19.
    ///         Above it the only cost is tokens that are never minted, which is harmless.
    function test_reserveIsAtOrAboveTheBalancePoint() public view {
        uint256 r = hook.exposed_polReserveBps();
        // R_balance = (k+1)/(3k+1) with k == 19 => 20/58, in bps.
        uint256 k = 19;
        uint256 balanceBps = ((k + 1) * 10_000) / (3 * k + 1); // 20*10000/58 == 3448
        assertEq(balanceBps, 3448, "balance point sanity");
        assertGe(r, balanceBps, "the reserve must not sit BELOW the balance point: quote would strand");
        // And not so far above that the raise is trivially over-collateralized.
        assertLe(r, balanceBps + 500, "the reserve should sit just above the balance point");
    }

    /// @notice The same statement in economic terms, measured off the real derivation: the reserve
    ///         valued at the curve terminal price is worth AT LEAST the graduation target.
    function test_reserveValuedAtTerminalPrice_coversTheRaise() public view {
        uint128 supply = 1_000_000 ether;
        uint96 target = 10 ether;
        (uint256 basePrice, uint256 slope) = hook.exposed_deriveCurve(supply, target);
        uint256 sellable = hook.exposed_sellableSupply(supply);
        uint256 reserve = uint256(supply) - sellable;

        uint256 pTerminalX36 = basePrice + slope * sellable; // SIGMA(1e36)-scaled quote per token
        uint256 reserveValue = (reserve * pTerminalX36) / BondingCurve.SCALE;

        assertGe(reserveValue, uint256(target), "the reserve must cover the raise at the terminal price");
    }
}
