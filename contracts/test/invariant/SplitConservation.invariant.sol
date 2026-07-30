// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {FeeRouterHarness} from "../mocks/FeeRouterHarness.sol";
import {SplitHandler} from "./handlers/SplitHandler.sol";
import {PoolId} from "v4-core/types/PoolId.sol";

contract SplitConservationInvariant is Test {
    FeeRouterHarness internal router;
    SplitHandler internal handler;
    PoolId internal pool;
    address internal creator = address(0xC0FFEE);

    function setUp() public {
        router = new FeeRouterHarness();
        pool = PoolId.wrap(bytes32(uint256(7)));
        router.setCreator(pool, creator);
        handler = new SplitHandler(router, pool, creator);
        // Give the handler the pool-creator role so its wash/stacked actions are legitimate.
        targetContract(address(handler));
    }

    /// Invariant 14: for every fee ever split, sum(four booked buckets) == cumulative fee.
    ///
    /// FIXED 2026-07-16. The previous formula was `bookedTreasury = tAcc + tSwept` (and likewise
    /// `cAcc + cClaimed`), which assumed a DECREMENTING model where `accrued` means "still owed" and
    /// a payout moves value from accrued to swept. FeeRouter does not implement that. It implements
    /// a WATERMARK model: `*Accrued` is cumulative-ever-booked and never decreases, `*Swept` /
    /// `*Claimed` is cumulative-ever-paid, and the outstanding amount is the difference (see
    /// _settleTreasurySweep / _settleCreatorClaim). Under that model `tAcc` ALREADY includes every
    /// swept wei, so adding tSwept double-counted every payout. The old assertion failed by exactly
    /// `toTreasury` after any sweep, which is the signature of that double-count, not a leak.
    /// `invariant_18_creatorWatermark` below asserts `cClaimed <= cAcc`, which only makes sense
    /// under the watermark model, so this file previously contradicted itself.
    ///
    /// The correct identity is the sum of the four cumulative accruals. Every bucket is now booked
    /// in ACC_PRECISION space and treasury takes the exact scaled remainder, so this is EXACT and
    /// needs no slack. Asserting equality (not approx) is deliberately STRICTER than before: a
    /// single wei of leak or double-book now fails.
    function invariant_14_splitConservation() public {
        (uint256 tAcc,, uint256 cAcc,, uint256 rAcc, uint256 sAcc,) = router.accrual(pool);
        uint256 totalScaled = tAcc + cAcc + rAcc + sAcc;
        assertEq(totalScaled, handler.ghost_totalFee() * 1e18);
    }

    /// Invariant 19 + 24: no claim ever pays out more than was accrued. Total value pulled by all
    /// beneficiaries never exceeds the total fee split (the router can never overdraw / mint).
    function invariant_19_24_noOverdraw() public {
        uint256 pulled = handler.ghost_totalCreatorClaimed() + handler.ghost_totalRewardClaimed()
            + handler.ghost_totalTreasurySwept();
        assertLe(pulled, handler.ghost_totalFee());
    }

    /// Invariant 18 (accrual side): the creator watermark never exceeds the creator accrual (no
    /// path claims more than booked; checks-effects-interactions holds the watermark <= accrued).
    function invariant_18_creatorWatermark() public {
        (,, uint256 cAcc, uint256 cClaimed,,,) = router.accrual(pool);
        assertLe(cClaimed, cAcc);
    }

    /// @dev Slack for de-scaling the ACC_PRECISION (1e18) indexes back to wei: at most a few wei of
    ///      rounding remnant across the fuzzed sequence. Kept tight so a real leak is still caught.
    function actorSlack() internal pure returns (uint256) {
        return 4; // one wei per high-precision bucket, generously
    }
}
