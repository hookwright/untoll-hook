// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {console2} from "forge-std/console2.sol";
import {MoneyPathsInvariant, MoneyHandler} from "../invariant/MoneyPaths.invariant.sol";

/// @notice Round 7: the cached MoneyPathsInvariant.invariant_graduatedFeeOnePercentEveryPath
///         counterexample (cache/invariant/failures/MoneyPathsInvariant/, written 2026-11-02 09:31,
///         before round 4 at 09:54) replayed call by call against the CURRENT MoneyHandler. Forge
///         refuses to replay it itself ("target selectors changed"). Senders and raw args are copied
///         verbatim from the cache file; every selector in it still exists on the handler.
contract ReplayRound7Test is MoneyPathsInvariant {
    function _step(string memory label) internal view {
        console2.log(label);
        console2.log("  gradSwaps", mh.ghost_gradSwaps(), "gradFeeOff", mh.ghost_gradFeeOff());
        console2.log("  unexpectedRevert", mh.ghost_unexpectedRevert());
    }

    function test_R7_replayCachedGraduatedFeeCounterexample() public {
        _step("setUp");
        vm.prank(0x0000000000000000000000000000000000001e86);
        mh.graduate(17729, 300000000000000000);
        _step("1 graduate(17729, 3e17)");

        vm.prank(0xa65Ef4F2C8F2e1DeE4597C437100b676E2CeF54e);
        mh.gradExactOut(
            628155680070173580048906978855195964777163847070477898644051785281834857967,
            13,
            4349889341395789648235,
            true
        );
        _step("2 gradExactOut(.., 13, 4.349e21, true)");

        vm.prank(0x0000000000000000000000000000000000001579);
        mh.gradExactOut(
            121803705471440498880622641131055195218361595805728172722177365112213838603,
            115792089237316195423570985008687907853269984665640564039457584007913129639933,
            0,
            false
        );
        _step("3 gradExactOut(.., max-2, 0, false)");

        vm.prank(0x3eC2b88f3A929c4bcD0534B1A1375bA357B10e30);
        mh.buy(
            14732741,
            384955641535363667745086505661482670396,
            413969963312870116117932855148507532609647
        );
        _step("4 buy(14732741, 3.849e38, 4.139e41)");

        // the invariant the cache file recorded as broken, plus its neighbours
        invariant_graduatedFeeOnePercentEveryPath();
        invariant_lockedSplitExact();
        invariant_escrowLedger();
        invariant_capsNeverBlockExistingPools();
        assertEq(mh.ghost_unexpectedRevert(), 0, "off-allowlist revert during replay");
    }
}
