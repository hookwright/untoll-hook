// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {HookTestBase} from "../integration/HookTestBase.sol";
import {FeeRouterHarness} from "../mocks/FeeRouterHarness.sol";
import {MockHookToken} from "../mocks/MockHookToken.sol";
import {FlashStakeActor} from "../mocks/Actors.sol";
import {PoolId} from "v4-core/types/PoolId.sol";
import {LaunchHookEvents} from "../../src/interfaces/Events.sol";
import {LaunchHookErrors} from "../../src/interfaces/Errors.sol";

/// @dev Extends HookTestBase so the referral-bind test can exercise the REAL LaunchHook.bindReferrer
///      on a properly mined + deployed hook (invariant 25), while keeping the isolated FeeRouterHarness
///      for the stake-multiplier / flash-stake tests (invariants 21/22), which need no pool plumbing.
contract ReferralAndHookTokenTest is HookTestBase {
    FeeRouterHarness internal router;
    MockHookToken internal hookToken;
    FlashStakeActor internal flasher;

    PoolId internal pool;
    uint16[4] internal splitB = [uint16(3500), 3000, 2500, 1000];

    function setUp() public override {
        super.setUp(); // stands up the PoolManager, mines + deploys the hook, initializes the pool
        router = new FeeRouterHarness();
        hookToken = new MockHookToken();
        flasher = new FlashStakeActor(router, hookToken);
        pool = PoolId.wrap(bytes32(uint256(42)));
        router.setCreator(pool, creator);
    }

    // --- Invariant 22: stake-timing / no flash-stake (the multiplier is applied PER EVENT at the
    //     time of the trade, so a stake bumped only at epoch close captures nothing on prior activity). ---

    function test_flashStakeAtBoundary_capturesNothing() public {
        // The flasher trades all epoch at the default 1.0x multiplier.
        flasher.tradeAtCurrentMultiplier(pool, 1000, splitB, creator);
        uint256 epoch = router.currentEpoch(pool);
        uint256 scoreBefore = router.activityScore(pool, epoch, address(flasher));

        // Then flash-stakes to 5.0x at the boundary (after activity was already metered at 1.0x).
        flasher.flashStakeAtBoundary(pool, 50_000);
        uint256 scoreAfter = router.activityScore(pool, epoch, address(flasher));

        // The already-metered activity does NOT retroactively gain the multiplier (inv.22): the score
        // is unchanged, so a boundary flash-stake captures no extra reward on past activity.
        assertEq(scoreAfter, scoreBefore);
    }

    function test_stakeBeforeTrade_appliesMultiplier() public {
        // Stake FIRST (the honest, must-stake-through path), then trade: the multiplier applies.
        flasher.flashStakeAtBoundary(pool, 20_000); // 2.0x before trading
        flasher.tradeAtCurrentMultiplier(pool, 1000, splitB, creator);
        uint256 epoch = router.currentEpoch(pool);
        // Activity is metered at 2.0x: score == toRewards * 2. toRewards = 1000*2500/10000 = 250.
        // The score is derived from the ACC_PRECISION(1e18)-scaled bucket share, so de-scale to
        // compare in wei. Score is only ever consumed as a ratio (score/totalActivityScore), so the
        // scale cancels and carrying it costs nothing.
        assertEq(router.activityScore(pool, epoch, address(flasher)) / 1e18, 250 * 2);
    }

    // --- IHookToken read shape (Model B): the mock returns the neutral 1.0x when inactive. ---

    function test_hookToken_inactive_returnsNeutral() public view {
        assertEq(hookToken.stakeMultiplierBps(bytes32(uint256(1)), address(1)), 10_000);
    }

    function test_hookToken_activeMultiplier() public {
        hookToken.setActive(true);
        hookToken.setMultiplier(bytes32(uint256(1)), address(1), 15_000);
        assertEq(hookToken.stakeMultiplierBps(bytes32(uint256(1)), address(1)), 15_000);
    }

    // --- Invariant 25: referral bind integrity ---
    //
    // MOVED 2026-07-19 to `test/unit/ReputationRegistry.t.sol`, together with the function it
    // covers. `referrerOf` and `bindReferrer` are no longer on `LaunchHook`; they are on the
    // extracted `ReputationRegistry`, written only by `TokenFactory`. All four bind-integrity
    // properties this used to assert are asserted there, against the registry.
}
