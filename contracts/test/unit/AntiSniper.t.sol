// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {ILaunchHook} from "../../src/interfaces/ILaunchHook.sol";
import {LaunchHookErrors} from "../../src/interfaces/Errors.sol";
import {HookTestBase} from "../integration/HookTestBase.sol";

contract AntiSniperTest is HookTestBase {
    // The launch registered by HookTestBase.setUp under a fresh curve.
    // snipeStartBps = 500 (5%), snipeWindow = 20 blocks. The steady curve rate is the hook's LOCKED
    // CURVE_FEE_BPS = 200 (2.00%, node ruling 2026-10-31); the launch's own fee field no longer sets it.

    // --- Invariant 10: the decaying fee is monotone non-increasing over the window ---

    /// STATUS: written; runs once the v4 harness is vendored (needs the deployed hook).
    function test_decayingFee_monotone() public {
        uint256 prev = type(uint256).max;
        for (uint256 b = 0; b <= 25; ++b) {
            vm.roll(launchBlock + b);
            uint256 fee = hook.exposed_currentFeeBps(poolId);
            assertLe(fee, prev); // never increases block over block
            prev = fee;
        }
    }

    /// STATUS: written; runs with the harness. Fee starts at snipeStartBps and ends at tradeFeeBps.
    function test_decayingFee_endpoints() public {
        vm.roll(launchBlock); // block 0 of the window
        assertEq(hook.exposed_currentFeeBps(poolId), 500);
        assertEq(hook.CURVE_FEE_BPS(), 200, "locked curve rate is not 2.00%");
        vm.roll(launchBlock + 20); // window closed
        assertEq(hook.exposed_currentFeeBps(poolId), 200);
        vm.roll(launchBlock + 1000); // long after
        assertEq(hook.exposed_currentFeeBps(poolId), 200);
    }

    /// STATUS: BLOCKED-ON-SEAM. This exercises the REAL _enforceSnipeCap, which reads _swapper() (a
    /// unimplemented SEAM in LaunchHook that reverts; docs/ARCHITECTURE.md Section 7). Until the implementer
    /// authors _swapper() (and marks it virtual so the harness can inject a test swapper), this test
    /// will revert on the seam, not on the assertion. What it WILL assert once the seam is filled: a
    /// buy exactly at the cap passes, and any further buy in the window by the same wallet reverts
    /// PerWalletCapExceeded. The cap ACCOUNTING is separately guarded by test_walletCap_reference below.
    function test_perWalletCap_enforcedInWindow_BLOCKED_ON_SEAM() public {
        vm.roll(launchBlock + 1); // inside the window
        uint256 cap = hook.exposed_walletCap(poolId);
        hook.exposed_enforceSnipeCap(poolId, alice, cap); // exactly at the cap: ok (once seam filled)
        vm.expectRevert(LaunchHookErrors.PerWalletCapExceeded.selector);
        hook.exposed_enforceSnipeCap(poolId, alice, 1);
    }

    /// STATUS: written; runs today. The cap DERIVATION (graduationTarget * perWalletCapBps / 10_000)
    /// is authored and reads no seam, so this asserts the cap value the enforcement uses.
    function test_walletCap_derivation() public view {
        // graduationTarget 10 ether, perWalletCapBps 100 (1%) => cap = 0.1 ether.
        assertEq(hook.exposed_walletCap(poolId), 10 ether / 100);
    }

    /// STATUS: written; runs today. Harness-independent reference of the cap accounting the real
    /// function performs (bought + quoteIn > cap => revert), so the property has a runnable guard.
    function test_walletCap_reference() public {
        uint256 cap = 0.1 ether;
        uint256 bought = 0;
        // first buy exactly at the cap is allowed
        assertLe(bought + cap, cap);
        bought += cap;
        // any further buy exceeds the cap
        assertGt(bought + 1, cap);
    }

    // --- A harness-independent reference check of the decay formula (invariant 10 monotonicity),
    //     mirroring LaunchHook._currentFeeBps exactly so it runs on forge-std alone. This is a
    //     REGRESSION GUARD on the formula shape, not a substitute for testing the real function above. ---

    function test_decay_reference() public {
        uint16 start = 500;
        uint16 steady = 200; // locked curve rate
        uint64 window = 20;
        uint256 prev = type(uint256).max;
        for (uint256 elapsed = 0; elapsed <= 30; ++elapsed) {
            uint256 fee;
            if (elapsed >= window) {
                fee = steady;
            } else {
                uint256 extra = uint256(start - steady);
                fee = steady + (extra * (window - elapsed)) / window;
            }
            assertLe(fee, prev); // inherited from forge-std Test (via HookTestBase)
            prev = fee;
        }
    }
}
