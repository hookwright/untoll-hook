// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {HookTestBase} from "../integration/HookTestBase.sol";
import {ReputationRegistry} from "../../src/reputation/ReputationRegistry.sol";

contract ReputationRegistryTest is HookTestBase {
    ReputationRegistry internal registry;
    address internal carol = address(0xCA401);

    function setUp() public override {
        super.setUp();
        registry = factory.registry();
    }

    // --- the four constraints ---

    /// Sole writer, welded in at construction and with no setter anywhere.
    function test_soleWriterIsTheFactory() public view {
        assertEq(registry.factory(), address(factory));
    }

    /// No address other than the factory can write, including the hook, the treasury, the pause
    /// guardian, and the deploy owner. There is no role to grant and nobody to grant it.
    function test_noOtherWriterExists() public {
        address[4] memory outsiders = [address(hook), treasury, pauseGuardian, address(this)];
        for (uint256 i = 0; i < outsiders.length; ++i) {
            vm.prank(outsiders[i]);
            vm.expectRevert(ReputationRegistry.NotFactory.selector);
            registry.bindReferrer(alice, bob);

            vm.prank(outsiders[i]);
            vm.expectRevert(ReputationRegistry.NotFactory.selector);
            registry.recordLaunch(creator);
        }
    }

    function test_zeroFactoryReverts() public {
        vm.expectRevert(ReputationRegistry.ZeroAddress.selector);
        new ReputationRegistry(address(0));
    }

    // --- bind integrity (invariant 25 / NF6), carried over from the in-hook implementation ---

    /// First-touch sticks, rebinding reverts, self-referral reverts, and a third party binding
    /// through the factory binds only THEIR OWN referrer. The last one is the NF6 property: the
    /// factory passes its own `msg.sender`, so the referrer value can only ride in the referred
    /// user's own signed transaction and cannot be front-run onto someone else's account.
    function test_bindIntegrity() public {
        vm.expectEmit(true, true, false, true, address(registry));
        emit ReputationRegistry.ReferrerBound(alice, bob);
        vm.prank(alice);
        factory.bindReferrer(bob);
        assertEq(registry.referrerOf(alice), bob, "first-touch bind must stick");
        assertEq(registry.totalBinds(), 1);

        vm.prank(alice);
        vm.expectRevert(ReputationRegistry.AlreadyReferred.selector);
        factory.bindReferrer(carol);
        assertEq(registry.referrerOf(alice), bob, "rebind must not change the first-touch referrer");

        vm.prank(bob);
        vm.expectRevert(ReputationRegistry.SelfReferral.selector);
        factory.bindReferrer(bob);
        assertEq(registry.referrerOf(bob), address(0), "self-referral must not bind");

        vm.prank(carol);
        factory.bindReferrer(alice);
        assertEq(registry.referrerOf(carol), alice, "carol binds her own referrer");
        assertEq(registry.referrerOf(alice), bob, "alice's referrer is unchanged by carol");
    }

    function test_bindZeroReferrerReverts() public {
        vm.prank(alice);
        vm.expectRevert(ReputationRegistry.ZeroAddress.selector);
        factory.bindReferrer(address(0));
    }

    // --- the property the extraction exists for ---

    /// The graph ACCUMULATES ACROSS LAUNCHES. This is the whole argument for the extraction: an
    /// equivalent counter kept inside the hook restarts at one on every launch under the ratified
    /// clone-per-launch architecture, because each clone carries its own storage.
    function test_launchCountAccumulatesAcrossLaunches() public {
        assertEq(registry.totalLaunches(), 0, "the clock starts on the first write, not on deploy");

        vm.prank(address(factory));
        registry.recordLaunch(creator);
        vm.prank(address(factory));
        registry.recordLaunch(creator);
        vm.prank(address(factory));
        registry.recordLaunch(alice);

        assertEq(registry.launchesCreated(creator), 2);
        assertEq(registry.launchesCreated(alice), 1);
        assertEq(registry.totalLaunches(), 3);
    }

    /// THE BIND DOES NOT PAY, asserted rather than asserted-in-a-comment. Binding a referrer moves
    /// no value into any bucket for either party. Nothing on a fee path reads `referrerOf`, and this
    /// pins that so a future change cannot quietly make the bind economic.
    function test_bindPaysNothing() public {
        uint256 creatorBefore = hook.claimableCreatorFee(poolId);
        uint256 aliceBefore = hook.claimableRewards(poolId, alice, hook.currentEpoch(poolId));
        uint256 bobBefore = hook.claimableRewards(poolId, bob, hook.currentEpoch(poolId));

        vm.prank(alice);
        factory.bindReferrer(bob);

        assertEq(hook.claimableCreatorFee(poolId), creatorBefore, "bind must not accrue to the creator");
        assertEq(
            hook.claimableRewards(poolId, alice, hook.currentEpoch(poolId)),
            aliceBefore,
            "bind must not accrue to the referred"
        );
        assertEq(
            hook.claimableRewards(poolId, bob, hook.currentEpoch(poolId)),
            bobBefore,
            "bind must not accrue to the referrer"
        );
    }
}
