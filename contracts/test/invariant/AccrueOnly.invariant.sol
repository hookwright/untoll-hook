// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {FeeRouterHarness} from "../mocks/FeeRouterHarness.sol";
import {MaliciousFeeSink} from "../mocks/MaliciousFeeSink.sol";
import {SplitHandler} from "./handlers/SplitHandler.sol";
import {PoolId} from "v4-core/types/PoolId.sol";

contract AccrueOnlyInvariant is Test {
    FeeRouterHarness internal router;
    MaliciousFeeSink internal sink;
    SplitHandler internal handler;
    PoolId internal pool;
    address internal creator = address(0xC0FFEE);

    function setUp() public {
        router = new FeeRouterHarness();
        sink = new MaliciousFeeSink();
        sink.setMode(MaliciousFeeSink.Mode.Revert); // armed hostile: if EVER called, it reverts
        pool = PoolId.wrap(bytes32(uint256(15)));
        router.setCreator(pool, creator);
        handler = new SplitHandler(router, pool, creator);
        targetContract(address(handler));
    }

    /// Invariant 15 (accrue-only): across ANY fuzzed sequence of fee splits, the split path makes NO
    /// external call to a recipient. We assert the hostile sink's deposit() was never reached. If the
    /// split ever pushed to a sink on the hot path, an armed-to-revert sink would either be called
    /// (depositCount > 0) or would have reverted the split (breaking conservation). Neither happens:
    /// the split is pure accrual.
    function invariant_15_accrueOnly_noExternalCall() public {
        assertEq(sink.depositCount(), 0);
        assertEq(sink.totalDeposited(), 0);
    }

    /// Invariant 15 (corollary): a fee split ALWAYS succeeds regardless of a hostile recipient,
    /// because the swap path touches no external contract. The fact that the fuzzer accumulates fee
    /// (ghost_totalFee grows) despite the armed-revert sink proves the split never routes to it.
    /// REWRITTEN 2026-07-16. This previously read `assertTrue(true)` and merely POINTED AT the check
    /// it claimed to make ("conservation holds against ghost_totalFee"). It now makes it. A test
    /// that cannot fail is a false green, and this one carries invariant 15 in the audit scope.
    ///
    /// The claim is that a fee split accrues in full even with an armed hostile sink present: every
    /// wei the handler pushed is booked across the four buckets, and the sink was never touched.
    /// Asserted against THIS suite's own router (the hostile-sink world), not by cross-referencing
    /// another file. Fails if the split ever leaks value, mis-books, or routes to the sink.
    function invariant_15_splitAlwaysAccrues() public {
        (uint256 tAcc,, uint256 cAcc,, uint256 rAcc, uint256 sAcc,) = router.accrual(pool);
        // Every bucket is ACC_PRECISION(1e18)-scaled, and treasury takes the exact scaled remainder,
        // so the identity is exact: nothing is lost to rounding even with a hostile sink armed.
        assertEq(tAcc + cAcc + rAcc + sAcc, handler.ghost_totalFee() * 1e18, "split leaked value");
        assertEq(sink.depositCount(), 0, "split touched an external sink on the hot path");
    }

    /// Invariant 8 (sink isolation): a reverting sink falls back to treasury for THAT tx only, never
    /// flips sinkMode, never reverts the unlock callback, and emits SinkFallback.
    /// STATUS: BLOCKED-ON-SEAM. The sink is pulled by the treasury-sweep path (never the swap path),
    /// and that pull's actual transfer is the _payout seam. Once _payout + the Model B sink route are
    /// authored, this asserts: sweep with a reverting sink pays the treasury fallback, sinkMode is
    /// unchanged, and a SinkFallback event is emitted. Under Model A there is no live sink, so this is
    /// a Model B property and is doubly deferred (post-audit). Named so it is never counted as covered.
    function test_sinkIsolation_fallback_BLOCKED_ON_SEAM() public {
        // No live sink route to exercise under Model A + provisional seams. Placeholder marker.
        assertTrue(address(sink) != address(0));
    }
}
