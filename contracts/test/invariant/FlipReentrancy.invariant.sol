// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {LaunchPoolBase} from "./LaunchPoolBase.sol";
import {MaliciousCreatorRecipient, MaliciousRouter} from "../mocks/MaliciousRecipient.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {ModifyLiquidityParams} from "v4-core/types/PoolOperation.sol";
import {ILaunchHook} from "../../src/interfaces/ILaunchHook.sol";
import {LaunchHookErrors} from "../../src/interfaces/Errors.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {Hooks} from "v4-core/libraries/Hooks.sol";
import {CustomRevert} from "v4-core/libraries/CustomRevert.sol";
import {LaunchToken} from "../../src/token/LaunchToken.sol";

contract FlipReentrancyInvariant is LaunchPoolBase {
    /// Invariant 3 (flip atomicity): the phase is NEVER observed stuck in the transient `Graduating`
    /// state between external transactions. The flip is all-or-nothing inside the crossing swap, so an
    /// external observer only ever sees Bonding or Graduated, never Graduating (which lives only inside
    /// the unlock callback).
    ///
    /// LIVE 2026-07-18: this now actually observes the flip. The fuzzer drives a real crossing swap on
    /// a real launch pool and afterInvariant() fails the suite if it did not, so "never Graduating"
    /// is asserted across the boundary instead of only over a pool that never moved.
    function invariant_03_neverStuckGraduating() public view {
        ILaunchHook.Phase phase = hook.exposed_phase(poolId);
        assertTrue(phase == ILaunchHook.Phase.Bonding || phase == ILaunchHook.Phase.Graduated);
    }

    /// Invariant 3 + 4 (monotone phase, no half-graduated): the phase only ever advances Bonding ->
    /// Graduated (never regresses, never partial). Ghost-tracked across the fuzz run.
    /// LIVE 2026-07-18: the fuzzer now actually reaches Graduated, so this is a real ratchet check
    /// rather than a statement about a constant.
    ///
    /// The ratchet lives in the HANDLER, not here: Foundry reverts the state an invariant function
    /// writes, so the previous `_seenMax = phase` at the end of this function never accumulated and
    /// the comparison was always against zero (measured 2026-07-18). The handler samples the phase
    /// after every successful swap and counts regressions; this asserts the count is zero, and also
    /// that the phase the fuzzer drove the pool to actually advanced past Bonding.
    function invariant_04_phaseMonotone() public view {
        assertEq(handler.ghost_phaseRegressions(), 0, "the phase went BACKWARDS");
        assertGe(uint256(hook.exposed_phase(poolId)), uint256(handler.ghost_maxPhase()));
    }

    /// Invariant 3 (flip finality, added 2026-07-18): mint is renounced by the flip and stays
    /// renounced. Once the pool is Graduated no subsequent call sequence can un-renounce it, so the
    /// curve can never re-open and mint against a supply the AMM is already pricing. Only assertable
    /// now that the fuzzer crosses the boundary.
    function invariant_03b_mintRenouncedAfterFlip() public view {
        if (hook.exposed_phase(poolId) != ILaunchHook.Phase.Graduated) return;
        assertTrue(LaunchToken(launchToken).mintRenounced(), "graduated but mint is not renounced");
    }

    /// @dev THE ANTI-VACUITY GATE + the revert allowlist. See LaunchPoolBase.
    function afterInvariant() public {
        _assertReachedGraduation();
        _assertOnlyAllowlistedReverts();
    }

    // ---- STRUCTURAL guard tests (runnable TODAY by forcing the phase via the harness) ----
    // These are unit-style assertions that live here because they prove the invariant-3/16 GUARD
    // SHAPE without needing the swap seam. They force the phase, then call the guarded entry points.

    /// Invariant 3 (guard shape): during Graduating, an external liquidity add reverts (only the
    /// flip's own insideFlip add is whitelisted, which no external caller can set).
    function test_guard_graduating_blocksExternalAdd() public {
        hook.exposed_setPhase(poolId, ILaunchHook.Phase.Graduating);
        // An external add during Graduating must hit the all-entry-point guard. v4 surfaces a hook
        // revert WRAPPED (CustomRevert.WrappedError) rather than bare, so we assert the wrapped shape
        // carrying our ReentrantDuringFlip selector. The guard itself is unchanged; only the harness
        // expectation is corrected to match how the PoolManager bubbles a beforeAddLiquidity revert.
        vm.prank(alice);
        _expectWrappedAddLiquidityRevert(LaunchHookErrors.ReentrantDuringFlip.selector);
        _callBeforeAddLiquidity();
    }

    /// Invariant 3 (guard shape): during Bonding, external LPing is locked (no shadow positions).
    function test_guard_bonding_blocksExternalAdd() public {
        // default launch is Bonding
        vm.prank(alice);
        _expectWrappedAddLiquidityRevert(LaunchHookErrors.ExternalLiquidityLocked.selector);
        _callBeforeAddLiquidity();
    }

    /// @dev v4's PoolManager catches a reverting hook call and re-reverts CustomRevert.WrappedError(
    ///      hook, hookSelector, innerReason, Hooks.HookCallFailed.selector). To assert that OUR guard
    ///      error is the reason bubbled up (and not, say, PoolNotInitialized firing first), we expect
    ///      the exact wrapped envelope around the given inner selector for the beforeAddLiquidity call.
    function _expectWrappedAddLiquidityRevert(bytes4 innerSelector) internal {
        vm.expectRevert(
            abi.encodeWithSelector(
                CustomRevert.WrappedError.selector,
                address(hook), // target address
                IHooks.beforeAddLiquidity.selector, // function selector
                abi.encodeWithSelector(innerSelector), // reason
                abi.encodeWithSelector(Hooks.HookCallFailed.selector) // details
            )
        );
    }

    /// Invariant 16 (steady-state reentrancy, guard shape): a malicious creator-recipient contract
    /// cannot double-pull the creator cut via reentrancy; the watermark advances before the payout.
    /// STATUS: BLOCKED-ON-SEAM for the actual payout transfer (_payout is a seam), so the reentrant
    /// call cannot yet fire; the CEI ordering that defeats it is proven in FeeRouter.t (settle
    /// advances the watermark before returning). This documents the end-to-end assertion for post-seam.
    function test_guard_steadyState_noDoublePull_BLOCKED_ON_SEAM() public {
        MaliciousCreatorRecipient evil = new MaliciousCreatorRecipient(ILaunchHook(address(hook)));
        evil.configure(poolId, false, true); // reenter on claim
        // Once _payout is authored, evil.pullCreatorFee() must pay exactly once; the reentrant claim
        // reverts NothingToClaim (watermark already advanced). Today the claim reverts on the seam.
        vm.expectRevert();
        evil.pullCreatorFee();
    }

    // --- helper: call the hook's beforeAddLiquidity as the PoolManager would ---
    function _callBeforeAddLiquidity() internal {
        // The real v4 flow routes beforeAddLiquidity through the PoolManager unlock; here we assert
        // the guard by attempting an add via the manager's modifyLiquidity router. This reverts with
        // the guard error during Bonding/Graduating (the property under test).
        ModifyLiquidityParams memory mp =
            ModifyLiquidityParams({tickLower: -60, tickUpper: 60, liquidityDelta: 1e18, salt: 0});
        modifyLiquidityRouter.modifyLiquidity(key, mp, "");
    }
}
