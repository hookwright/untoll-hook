// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

// Gate round 1 (protocol-designer, 2026-11-02): locked fees and split, every graduated swap path
// charged, TVL caps, crew stream, buyback vault. Sits beside the independent Gauntlet.t.sol.

import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {PoolSwapTest} from "v4-core/test/PoolSwapTest.sol";
import {SwapParams} from "v4-core/types/PoolOperation.sol";

import {LaunchPoolBase} from "../invariant/LaunchPoolBase.sol";
import {LaunchToken} from "../../src/token/LaunchToken.sol";
import {ILaunchHook} from "../../src/interfaces/ILaunchHook.sol";
import {LaunchHookErrors} from "../../src/interfaces/Errors.sol";

contract GateRound1Test is LaunchPoolBase {
    using PoolIdLibrary for PoolKey;

    address internal bob = address(0xB0B);
    address internal crewKey = address(0xC3E7);
    address internal vault = address(0xBB7);
    uint256 internal nonce;

    function setUp() public override {
        super.setUp();
        _fund(alice);
        _fund(bob);
    }

    function _fund(address a) internal {
        quote.mint(a, 1e30);
        vm.startPrank(a);
        quote.approve(address(swapRouter), type(uint256).max);
        LaunchToken(launchToken).approve(address(swapRouter), type(uint256).max);
        vm.stopPrank();
    }

    function _swap(PoolKey memory k, address actor, bool zeroForOne, int256 amountSpecified) internal {
        uint160 limit = zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;
        vm.prank(actor);
        swapRouter.swap(
            k,
            SwapParams({zeroForOne: zeroForOne, amountSpecified: amountSpecified, sqrtPriceLimitX96: limit}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    function extSwap(PoolKey memory k, address actor, bool zfo, int256 amt) external {
        _swap(k, actor, zfo, amt);
    }

    function _buyDir(PoolKey memory k, address tok) internal pure returns (bool) {
        return Currency.unwrap(k.currency1) == tok;
    }

    function _booked(PoolId id) internal view returns (uint256 b) {
        (b,) = hook.exposed_accrualTotals(id);
    }

    function _params(uint96 target) internal view returns (ILaunchHook.LaunchParams memory p) {
        p.creator = creator;
        p.graduationTarget = target;
        p.curveSupply = uint128(CURVE_SUPPLY);
        p.tradeFeeBps = 200;
        p.perWalletCapBps = 10_000;
        p.bucketBps = [uint16(1500), 4500, 2500, 1500];
    }

    function _launch(ILaunchHook.LaunchParams memory p) internal returns (address tok, PoolId id, PoolKey memory k) {
        nonce++;
        (tok, id) = factory.launch(Currency.wrap(address(quote)), string(abi.encodePacked("R", nonce)), "R", p);
        k = _keyFor(address(quote), tok);
    }

    function extLaunch(ILaunchHook.LaunchParams memory p) external {
        _launch(p);
    }

    function _graduate() internal {
        _swap(key, bob, _buyDir(key, launchToken), -int256(12 ether));
        assertEq(uint256(hook.phaseOf(poolId)), uint256(ILaunchHook.Phase.Graduated), "setup: no flip");
    }

    // ------------------------------------------------------------ (1) locked rates and split
    function test_R1_lockedFeeConfigView() public view {
        (uint16 c, uint16 g, uint16[4] memory s) = hook.lockedFeeConfig();
        assertEq(c, 200);
        assertEq(g, 100);
        assertEq(s[0], 1500);
        assertEq(s[1], 4500);
        assertEq(s[2], 2500);
        assertEq(s[3], 1500);
        uint16[4] memory snap = hook.exposed_bucketBps(poolId);
        assertEq(snap[1], 4500, "snapshot is not the locked split");
    }

    function test_R1_launchRefusesOtherFee() public {
        ILaunchHook.LaunchParams memory p = _params(uint96(TARGET));
        p.tradeFeeBps = 100;
        vm.expectRevert(LaunchHookErrors.FeeNotLocked.selector);
        this.extLaunch(p);
    }

    function test_R1_launchRefusesOtherSplitThatSumsTo100() public {
        ILaunchHook.LaunchParams memory p = _params(uint96(TARGET));
        p.bucketBps = [uint16(3500), 3000, 2500, 1000];
        vm.expectRevert(LaunchHookErrors.InvalidBucketSplit.selector);
        this.extLaunch(p);
    }

    function test_R1_zeroFeeFieldGetsLockedRate() public {
        ILaunchHook.LaunchParams memory p = _params(uint96(TARGET));
        p.tradeFeeBps = 0;
        (address tok, PoolId id, PoolKey memory k) = _launch(p);
        uint256 b0 = _booked(id);
        _swap(k, alice, _buyDir(k, tok), -int256(1 ether));
        assertApproxEqAbs(_booked(id) - b0, (1 ether * 200) / 10_000, 1, "curve fee is not 2.00%");
    }

    // ------------------------------------------------------------ (2) every graduated path pays 1.00%
    function test_R2_graduatedExactInBuy() public {
        _graduate();
        uint256 b0 = _booked(poolId);
        _swap(key, alice, _buyDir(key, launchToken), -int256(1 ether));
        assertApproxEqAbs(_booked(poolId) - b0, (1 ether * 100) / 10_000, 1);
    }

    function test_R2_graduatedExactInSell() public {
        _graduate();
        uint256 amt = LaunchToken(launchToken).balanceOf(bob) / 20;
        uint256 b0 = _booked(poolId);
        uint256 q0 = quote.balanceOf(bob);
        _swap(key, bob, !_buyDir(key, launchToken), -int256(amt));
        uint256 f = _booked(poolId) - b0;
        uint256 received = quote.balanceOf(bob) - q0;
        assertGt(f, 0, "sell paid no fee");
        assertApproxEqAbs(f, ((received + f) * 100) / 10_000, 1, "sell fee != 1.00% of gross quote out");
    }

    function test_R2_graduatedExactOutBuy() public {
        _graduate();
        uint256 b0 = _booked(poolId);
        uint256 q0 = quote.balanceOf(alice);
        uint256 t0 = LaunchToken(launchToken).balanceOf(alice);
        _swap(key, alice, _buyDir(key, launchToken), int256(100 ether));
        uint256 f = _booked(poolId) - b0;
        uint256 paid = q0 - quote.balanceOf(alice);
        assertEq(LaunchToken(launchToken).balanceOf(alice) - t0, 100 ether, "exact-out amount not delivered");
        assertGt(f, 0, "exact-out buy paid no fee");
        // round 3 (F6): 1.00% of the TOTAL paid, exact: f == ceil(ammIn / 99), so 100f in [paid, paid + 99)
        assertEq(f, (paid - f + 98) / 99, "exact-out buy fee != ceil(AMM input / 99)");
        assertGe(f * 100, paid, "exact-out buy under 1.00% of paid");
        assertLt(f * 100, paid + 99, "exact-out buy over 1.00% of paid");
    }

    function test_R2_graduatedExactOutSell() public {
        _graduate();
        uint256 b0 = _booked(poolId);
        uint256 q0 = quote.balanceOf(bob);
        _swap(key, bob, !_buyDir(key, launchToken), int256(0.1 ether));
        assertEq(quote.balanceOf(bob) - q0, 0.1 ether, "exact-out sell did not deliver the asked quote");
        // round 3 (F6): 1.00% of the GROSS quote out, exact: f == ceil(out / 99)
        uint256 fs = _booked(poolId) - b0;
        assertEq(fs, (uint256(0.1 ether) + 98) / 99, "exact-out sell fee off");
        assertGe(fs * 100, 0.1 ether + fs, "exact-out sell under 1.00% of gross");
    }

    function test_R2_crossingSwapChargedOnceAtCurveRate() public {
        uint256 b0 = _booked(poolId);
        _swap(key, bob, _buyDir(key, launchToken), -int256(12 ether));
        // the whole gross pays the curve rate inside _bondingSwap, and the AMM remainder is not
        // charged a second time in afterSwap
        // round 5 (S3-1): curve rate on the curve-filled quote, graduated rate on the overflow that
        // filled on the seeded AMM, so the total sits strictly between 1.00% and 2.00% of the gross.
        uint256 fee = _booked(poolId) - b0;
        assertLt(fee, (12 ether * 200) / 10_000, "crossing swap fee at or above the curve rate on the whole gross");
        assertGt(fee, (12 ether * 100) / 10_000, "crossing swap fee under the graduated rate");
    }

    // ------------------------------------------------------------ (3) TVL caps
    function test_R3_poolCapBoundsTargetAtLaunch() public {
        (, PoolId id,) = _launch(_params(uint96(900_000 ether)));
        (, uint256 target) = hook.progressOf(id);
        assertEq(target, hook.poolCap(), "target not bounded by the per-pool cap");
    }

    // Round 3 (F1): the per-buy pool cap is GONE by finding, so the old "refuses a crossing deposit
    // on an existing pool" property is reversed. Kept: a lowered pool cap bounds every NEW target, so
    // no pool can ever escrow past the cap it registered under.
    function test_R3_poolCapBindsNewTargetNotExistingPool() public {
        uint256 g = hook.globalCap();
        vm.prank(pauseGuardian);
        hook.setTvlCaps(5 ether, g);
        _swap(key, alice, _buyDir(key, launchToken), -int256(4 ether)); // 3.92 escrowed
        this.extSwap(key, alice, _buyDir(key, launchToken), -int256(2 ether)); // 5.88: existing pool clears
        (uint256 raised,) = hook.progressOf(poolId);
        assertGt(raised, 5 ether, "existing pool held to a cap lowered after it registered");
        (, PoolId id2,) = _launch(_params(uint96(TARGET)));
        (, uint256 t2) = hook.progressOf(id2);
        assertEq(t2, 5 ether, "new target not bounded by the lowered pool cap");
        _swap(key, alice, !_buyDir(key, launchToken), -int256(LaunchToken(launchToken).balanceOf(alice) / 2));
    }

    function test_R3_globalCapRefusesCrossingDeposit() public {
        uint256 pc = hook.poolCap(); // read before the prank (see above)
        vm.prank(pauseGuardian);
        hook.setTvlCaps(pc, 15 ether);
        (address tok, PoolId id, PoolKey memory k) = _launch(_params(uint96(TARGET)));
        _swap(key, alice, _buyDir(key, launchToken), -int256(9 ether)); // 8.82 in pool A
        vm.expectRevert();
        this.extSwap(k, alice, _buyDir(k, tok), -int256(9 ether)); // 17.64 total, refused
        _swap(k, alice, _buyDir(k, tok), -int256(6 ether)); // 14.70 total, accepted
        assertEq(hook.escrowedByQuote(address(quote)), 14.7 ether, "global escrow ledger off");
        (uint256 rB,) = hook.progressOf(id);
        assertEq(rB, 5.88 ether);
    }

    function test_R3_capSetterBounded() public {
        vm.expectRevert(LaunchHookErrors.NotAuthorizedToUnpause.selector);
        hook.setTvlCaps(1, 1);
        uint256 maxPool = hook.MAX_POOL_CAP();
        uint256 maxGlobal = hook.MAX_GLOBAL_CAP();
        vm.startPrank(pauseGuardian);
        vm.expectRevert(LaunchHookErrors.CapAboveHardLimit.selector);
        hook.setTvlCaps(maxPool + 1, 1);
        vm.expectRevert(LaunchHookErrors.CapAboveHardLimit.selector);
        hook.setTvlCaps(1, maxGlobal + 1);
        hook.setTvlCaps(maxPool, maxGlobal);
        vm.stopPrank();
    }

    function test_R3_flipReleasesGlobalEscrow() public {
        _graduate();
        assertEq(hook.escrowedByQuote(address(quote)), 0, "graduated raise still counted as escrow");
    }

    // ------------------------------------------------------------ (4) crew stream
    function test_R4_crewStream() public {
        _swap(key, alice, _buyDir(key, launchToken), -int256(4 ether));
        uint256 owed = hook.claimableCrew(poolId);
        assertApproxEqAbs(owed, (((4 ether * 200) / 10_000) * 2500) / 10_000, 1, "crew share != 25% of fee");
        vm.expectRevert(LaunchHookErrors.NotCrewKey.selector);
        hook.sweepCrew(poolId, alice); // no key registered
        vm.prank(alice);
        vm.expectRevert(LaunchHookErrors.NotCrewKey.selector);
        hook.setCrewKey(poolId, alice); // only the protocol registers first
        hook.setCrewKey(poolId, crewKey); // deployOwner == this test
        vm.prank(alice);
        vm.expectRevert(LaunchHookErrors.NotCrewKey.selector);
        hook.sweepCrew(poolId, alice);
        vm.prank(crewKey);
        hook.sweepCrew(poolId, address(0xD00D));
        assertEq(quote.balanceOf(address(0xD00D)), owed, "crew sweep != claimable");
        assertEq(hook.claimableCrew(poolId), 0);
        // the protocol cannot redirect a registered key; the key can rotate itself
        vm.expectRevert(LaunchHookErrors.NotCrewKey.selector);
        hook.setCrewKey(poolId, address(this));
        vm.prank(crewKey);
        hook.setCrewKey(poolId, address(0xC4E8));
        assertEq(hook.crewKeyOf(poolId), crewKey, "S3-4: a proposal must not move the key");
        vm.prank(address(0xC4E8));
        hook.acceptCrewKey(poolId);
        assertEq(hook.crewKeyOf(poolId), address(0xC4E8));
        assertTrue(hook.crewEscrowOf(poolId) != address(0));
    }

    // ------------------------------------------------------------ (5) buyback vault
    function test_R5_buybackVault() public {
        address vault2 = address(0xBB8);
        // nothing accrued and no vault yet: a sweep refuses
        vm.expectRevert(LaunchHookErrors.VaultNotSet.selector);
        hook.sweepBuyback(poolId);
        vm.prank(alice);
        vm.expectRevert(LaunchHookErrors.NotAuthorizedToUnpause.selector);
        hook.setBuybackVault(alice);

        // branch 1 (S3-3): first set with zero accrued buyback applies at once, nothing pending
        hook.setBuybackVault(vault);
        assertEq(hook.buybackVault(), vault, "first set with zero accrual must apply immediately");
        assertEq(hook.pendingBuybackVault(), address(0), "first set with zero accrual must not queue");
        vm.expectRevert(LaunchHookErrors.NoPendingVault.selector);
        hook.executeBuybackVaultChange();

        // a trade accrues the buyback share
        _swap(key, alice, _buyDir(key, launchToken), -int256(4 ether));
        uint256 owed = hook.claimableBuyback(poolId);
        assertApproxEqAbs(owed, (((4 ether * 200) / 10_000) * 1500) / 10_000, 1, "buyback share != 15% of fee");
        assertGt(owed, 0, "trade did not accrue buyback");

        // branch 2: with buyback accrued, a later set queues behind the 48-hour delay
        hook.setBuybackVault(vault2);
        assertEq(hook.buybackVault(), vault, "queued change must not apply at once");
        assertEq(hook.pendingBuybackVault(), vault2, "second set did not queue");
        vm.expectRevert(LaunchHookErrors.VaultChangeNotReady.selector);
        hook.executeBuybackVaultChange();

        // inside the window every sweep still pays the current vault
        vm.prank(alice); // anyone may trigger; value goes only to the vault
        hook.sweepBuyback(poolId);
        assertEq(quote.balanceOf(vault), owed, "vault did not receive the buyback bucket");
        vm.expectRevert(LaunchHookErrors.NothingToClaim.selector);
        hook.sweepBuyback(poolId);

        vm.warp(block.timestamp + 48 hours - 1);
        vm.expectRevert(LaunchHookErrors.VaultChangeNotReady.selector);
        hook.executeBuybackVaultChange();
        vm.warp(block.timestamp + 1);
        hook.executeBuybackVaultChange();
        assertEq(hook.buybackVault(), vault2, "queued change did not execute after 48 hours");
        assertEq(hook.pendingBuybackVault(), address(0), "pending not cleared");

        // after the change, the next accrual pays the new vault only
        _swap(key, bob, _buyDir(key, launchToken), -int256(2 ether));
        uint256 owed2 = hook.claimableBuyback(poolId);
        assertGt(owed2, 0, "second trade did not accrue buyback");
        hook.sweepBuyback(poolId);
        assertEq(quote.balanceOf(vault2), owed2, "new vault did not receive the bucket");
        assertEq(quote.balanceOf(vault), owed, "old vault paid after the change");
    }

    // ------------------------------------------------------------ conservation across all four buckets
    function testFuzz_R6_bucketsSumToFeeLocked(uint256 amt) public {
        amt = bound(amt, 1e12, 9 ether);
        uint256 b0 = _booked(poolId);
        _swap(key, alice, _buyDir(key, launchToken), -int256(amt));
        uint256 fee = (amt * 200) / 10_000;
        assertApproxEqAbs(_booked(poolId) - b0, fee, 1);
        assertApproxEqAbs(hook.claimableCreatorFee(poolId), (fee * 4500) / 10_000, 1);
        assertApproxEqAbs(hook.claimableCrew(poolId), (fee * 2500) / 10_000, 1);
        assertApproxEqAbs(hook.claimableBuyback(poolId), (fee * 1500) / 10_000, 1);
    }
}
