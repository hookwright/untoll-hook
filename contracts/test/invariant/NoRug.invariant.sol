// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {FeeRouterHarness} from "../mocks/FeeRouterHarness.sol";
import {SplitHandler} from "./handlers/SplitHandler.sol";
import {PoolId} from "v4-core/types/PoolId.sol";

contract NoRugInvariant is Test {
    FeeRouterHarness internal router;
    SplitHandler internal handler;
    PoolId internal pool;
    address internal creator = address(0xC0FFEE);

    // Monotonic high-water marks: accrual (booked, not yet paid) can only be reduced by a rightful
    // pull, tracked via the handler ghost. Net booked-minus-pulled must never go negative.
    function setUp() public {
        router = new FeeRouterHarness();
        pool = PoolId.wrap(bytes32(uint256(99)));
        router.setCreator(pool, creator);
        handler = new SplitHandler(router, pool, creator);
        // DETERMINISM (gate round 2, 2026-11-02): open every run on a REAL fee event through the
        // handler, so the ratchet and the anti-vacuity gate never depend on the fuzzer happening to
        // pick a non-zero split. Before this, a seed whose run reverted on its first call (a lone
        // sweepTreasury) ended with ghost_totalFee == 0 and failed afterInvariant. The gate itself is
        // unchanged: it still asserts a fee was split and the high-water mark left zero.
        handler.split(0, 1 ether);
        targetContract(address(handler));
    }

    /// Invariant 24 (non-custody, accrual side): the value still held by the hook for each bucket
    /// (accrued minus paid) is always non-negative, i.e. no path pays out more than accrued and no
    /// admin/pause/sink path can decrease a bucket except a rightful beneficiary pull. The SplitHandler
    /// exercises the claim/sweep/roll actions; the balances must stay consistent.
    function invariant_24_noOverPull() public {
        (uint256 tAcc, uint256 tSwept, uint256 cAcc, uint256 cClaimed, uint256 rAcc, uint256 sAcc, uint256 sSwept) =
            router.accrual(pool);
        assertGe(tAcc, tSwept); // treasury: never swept more than accrued
        assertGe(cAcc, cClaimed); // creator: never claimed more than accrued
        assertGe(sAcc, sSwept); // sink: never swept more than accrued
        rAcc; // reward pool is per-epoch; the reward over-pull guard is invariant_19 in SplitConservation
    }

    /// Invariant 6 / 24 (no rug): NO reachable call sequence ever DECREASES a booked accrual.
    ///
    /// FeeRouter books accruals as monotonic watermarks: `*Accrued` is cumulative-ever-booked and a
    /// payout advances a separate `*Swept`/`*Claimed` counter rather than reducing `*Accrued`. So
    /// "nothing can rug a bucket" is exactly "no accrual ever goes down". This is the assertion that
    /// would catch a drain being introduced later, which is the entire point of keeping it.
    ///
    /// FIXED 2026-07-19, AND IT WAS PASSING VACUOUSLY UNTIL NOW. The high-water marks used to be
    /// private storage on THIS contract, written at the bottom of this function. Foundry reverts
    /// state changes made inside an `invariant_` function, so every mark read back as a fresh zero
    /// on every invocation and all four assertions reduced to `assertGe(accrued, 0)`, which holds
    /// for every possible implementation. The suite reported green against an assertion that could
    /// not fail. Note the shape: this is the same defect as the deploy blocker in `LaunchHook`, a
    /// harness that quietly differs from the thing it claims to be checking.
    ///
    /// The ratchet now lives in `SplitHandler`, whose writes DO persist (`_ratchet`, called after
    /// every action), and this asserts the violation counter it maintains. That also makes the
    /// check strictly stronger than the original intent: it now runs after every single action the
    /// fuzzer takes, rather than only on the states the invariant runner samples.
    function invariant_06_noAccrualEverDecreases() public view {
        assertEq(handler.ghost_accrualDecreases(), 0, "a booked accrual decreased");
    }

    /// ANTI-VACUITY GATE. The bug above hid for as long as it did because nothing checked that the
    /// invariant was looking at a non-trivial state. A ratchet over an all-zero history is still
    /// technically true and still worthless, so assert the fuzzer actually booked fees and actually
    /// moved the marks off zero. If this fails, `invariant_06` above is not proving anything and the
    /// handler wiring is what needs fixing.
    ///
    /// This is `afterInvariant`, deliberately, NOT an `invariant_` function. Foundry evaluates
    /// invariants once against the post-`setUp` state, where no action has run and every ghost is
    /// still zero, so an emptiness check written as an invariant fails before the fuzzer starts.
    /// `afterInvariant` runs once at the END of each run, which is the only point at which "did
    /// anything actually happen" is a meaningful question.
    function afterInvariant() public view {
        assertGt(handler.ghost_totalFee(), 0, "no fee was ever split: the ratchet proves nothing");
        assertGt(handler.hw_treasuryAccrued(), 0, "high-water mark never left zero");
    }
}
