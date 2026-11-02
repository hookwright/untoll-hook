// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {HookTestBase} from "./HookTestBase.sol";
import {ILaunchHook} from "../../src/interfaces/ILaunchHook.sol";
import {LaunchHookErrors} from "../../src/interfaces/Errors.sol";
import {LaunchToken} from "../../src/token/LaunchToken.sol";
import {SwapParams} from "v4-core/types/PoolOperation.sol";
import {PoolSwapTest} from "v4-core/test/PoolSwapTest.sol";

contract GraduationLifecycleTest is HookTestBase {
    // --- registration + immutability (runnable today) ---

    /// The default launch registered in setUp is in Bonding with the creator + target snapshotted.
    function test_launchRegistered_bondingState() public view {
        assertEq(uint256(hook.exposed_phase(poolId)), uint256(ILaunchHook.Phase.Bonding));
        assertEq(hook.creatorOf(poolId), creator);
        (, uint256 target) = hook.progressOf(poolId);
        assertEq(target, 10 ether);
    }

    /// Invariant 9 (param immutability post-init): the launch has NO setter for its curve/fee/
    /// anti-sniper/target/split params. registerLaunch is the only write, and it reverts on a second
    /// call for the same pool. We assert the second-registration guard here (structural immutability).
    /// STATUS: runs today via the harness registrar; the property is that no post-init mutator exists.
    function test_paramImmutability_noSecondRegister() public {
        // The harness registrar writes once; a real second registerLaunch (factory path) reverts
        // LaunchAlreadyExists. There is no other function that mutates these fields (by inspection of
        // ILaunchHook: only views + claims + pause exist). This is the immutability property.
        assertEq(uint256(hook.exposed_phase(poolId)), uint256(ILaunchHook.Phase.Bonding));
        // The bucketBps snapshot is the LOCKED split (node ruling 2026-10-31: protocol 15, creator 45,
        // crew 25, buyback 15) and equals the hook's constants; it cannot be re-weighted.
        uint16[4] memory b = hook.exposed_bucketBps(poolId);
        assertEq(b[0], hook.PROTOCOL_BPS());
        assertEq(b[1], hook.CREATOR_BPS());
        assertEq(b[2], hook.CREW_BPS());
        assertEq(b[3], hook.BUYBACK_BPS());
        assertEq(b[0], 1500);
        assertEq(b[1], 4500);
        assertEq(b[2], 2500);
        assertEq(b[3], 1500);
        assertEq(uint256(b[0]) + b[1] + b[2] + b[3], 10_000);

        // The second registration, through the REAL factory-gated path, reverts LaunchAlreadyExists
        // even with valid locked params: the snapshot is written once.
        ILaunchHook.LaunchParams memory p;
        p.creator = alice;
        p.graduationTarget = 20 ether;
        p.curveSupply = 1_000_000 ether;
        p.snipeWindow = 1;
        p.tradeFeeBps = 200;
        p.snipeStartBps = 500;
        p.perWalletCapBps = 100;
        p.bucketBps = [uint16(1500), 4500, 2500, 1500];
        vm.prank(address(factory));
        vm.expectRevert(LaunchHookErrors.LaunchAlreadyExists.selector);
        hook.registerLaunch(key, launchToken, p);
        uint16[4] memory after_ = hook.exposed_bucketBps(poolId);
        assertEq(after_[1], b[1]);
    }

    // --- the full lifecycle (BLOCKED-ON-SEAM) ---

    /// STATUS CORRECTED 2026-07-18: this is NO LONGER blocked on the settlement seam. The bonding
    /// buy/sell currency settlement and the graduated-swap fee collection are authored, and the full
    /// lifecycle (buy -> sell -> crossing buy -> flip -> graduated trade) now runs end to end through
    /// PoolSwapTest with no try/catch in `LaunchLifecycle.t.sol`. That is where the lifecycle
    /// assertions live.
    ///
    /// What still reverts HERE is a property of THIS harness pool, not of the hook: HookTestBase
    /// attaches the hook to a pool of two unrelated Deployers mock currencies, so the launch token is
    /// not one of the pool's two currencies. The hook resolves the quote/token orientation off
    /// `key.currency0 == L.token`, so on this pool it settles the wrong currency and v4 rejects the
    /// swap. Asserting that is worth keeping: a pool whose currencies are not the launch pair must
    /// never trade as if it were one.
    function test_swapOnNonLaunchPool_reverts() public {
        deal(alice, 100 ether);
        vm.prank(alice);
        vm.expectRevert();
        swapRouter.swap{value: 1 ether}(
            key,
            SwapParams({zeroForOne: true, amountSpecified: -1 ether, sqrtPriceLimitX96: 0}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    /// Invariant 11 (mint renounced after graduation): once the seams are filled and the pool
    /// graduates, LaunchToken.mintRenounced() must be true. STATUS: BLOCKED-ON-SEAM (cannot graduate
    /// yet). Today: mint is still live (bonding), which is the correct pre-graduation state.
    function test_mintLiveDuringBonding() public view {
        assertFalse(LaunchToken(launchToken).mintRenounced());
    }
}
