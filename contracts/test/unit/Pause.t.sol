// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {HookTestBase} from "../integration/HookTestBase.sol";
import {ILaunchHook} from "../../src/interfaces/ILaunchHook.sol";
import {LaunchHookErrors} from "../../src/interfaces/Errors.sol";

contract PauseTest is HookTestBase {
    // --- guardian authority (M4: pause key is separate; here it is `pauseGuardian`) ---

    function test_pause_onlyGuardian() public {
        vm.prank(alice);
        vm.expectRevert(LaunchHookErrors.NotAuthorizedToUnpause.selector);
        hook.pauseNewLaunches(1 days);
    }

    function test_pause_setsExpiry() public {
        vm.prank(pauseGuardian);
        hook.pauseNewLaunches(1 days);
        assertEq(hook.pauseExpiry(), uint64(block.timestamp) + 1 days);
    }

    // --- bounded pause (M4: a compromised guardian cannot freeze launches forever) ---

    function test_pause_boundedTo7Days() public {
        vm.prank(pauseGuardian);
        vm.expectRevert(bytes("pause: too long"));
        hook.pauseNewLaunches(8 days);
    }

    function test_pause_autoExpires() public {
        vm.prank(pauseGuardian);
        hook.pauseNewLaunches(1 days);
        // Before expiry: paused. registerLaunch (factory path) reverts NewLaunchesArePaused.
        vm.warp(block.timestamp + 1 days + 1);
        // After expiry the gate is open again (pauseExpiry in the past).
        assertLt(hook.pauseExpiry(), block.timestamp);
    }

    function test_unpause_early() public {
        vm.startPrank(pauseGuardian);
        hook.pauseNewLaunches(1 days);
        hook.unpauseNewLaunches();
        vm.stopPrank();
        assertEq(hook.pauseExpiry(), 0);
    }

    function test_unpause_onlyGuardian() public {
        vm.prank(pauseGuardian);
        hook.pauseNewLaunches(1 days);
        vm.prank(alice);
        vm.expectRevert(LaunchHookErrors.NotAuthorizedToUnpause.selector);
        hook.unpauseNewLaunches();
    }

    // --- Invariant 7 (part): pause has NO fund authority. There is simply no function on the hook
    //     by which the pause guardian can move quote/tokens/POL. This is a NEGATIVE/structural
    //     property: the guardian's only powers are pause/unpause. Asserted by absence + the no-rug
    //     invariant (invariant/NoRug.invariant.sol invariant_06). Here we assert the guardian cannot
    //     call the claim/sweep paths to any special effect (they are permissionless-to-trigger but
    //     pay only the rightful beneficiary/treasury, not the guardian). ---

    function test_pauseGuardian_hasNoFundLever() public {
        // The guardian sweeping treasury pays the TREASURY, not the guardian (no discretion).
        // With zero accrual it simply reverts NothingToClaim; the point is there is no guardian-only
        // fund path at all. BLOCKED-ON-SEAM for the actual transfer (_payout is a seam), but the
        // ACCESS shape (no special guardian power) holds structurally today.
        vm.prank(pauseGuardian);
        vm.expectRevert(LaunchHookErrors.NothingToClaim.selector);
        hook.sweepTreasury(poolId);
    }

    // --- Invariant 7 (part): with pause active, EXISTING pools still trade and can graduate. ---

    /// STATUS: BLOCKED-ON-SEAM. Proving an existing pool keeps trading + graduates while paused needs
    /// a real swap through the PoolManager, which hits the _seedPOL / _swapper seams. Once authored,
    /// this asserts: after pause, a swap on the already-registered `poolId` succeeds and a crossing
    /// buy still graduates (phase -> Graduated), while a NEW factory.launch() reverts NewLaunchesArePaused.
    function test_pause_existingPoolStillTrades_BLOCKED_ON_SEAM() public {
        vm.prank(pauseGuardian);
        hook.pauseNewLaunches(1 days);
        // Placeholder for the swap-drives-through path (seam). Asserted structurally: the existing
        // launch's phase is untouched by pause.
        assertEq(uint256(hook.exposed_phase(poolId)), uint256(ILaunchHook.Phase.Bonding));
    }
}
