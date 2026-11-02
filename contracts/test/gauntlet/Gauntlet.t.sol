// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

// Independent gauntlet (security-sentinel, 2026-11-02). Written in a scratch clone, never in repos/.
// A failing test here is a FINDING against the chair's minimum mainnet gate, not a test bug.

import {Vm} from "forge-std/Vm.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "v4-core/types/Currency.sol";
import {StateLibrary} from "v4-core/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {PoolSwapTest} from "v4-core/test/PoolSwapTest.sol";
import {SwapParams} from "v4-core/types/PoolOperation.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";

import {LaunchPoolBase} from "../invariant/LaunchPoolBase.sol";
import {LaunchToken} from "../../src/token/LaunchToken.sol";
import {ILaunchHook} from "../../src/interfaces/ILaunchHook.sol";
import {LaunchHookErrors} from "../../src/interfaces/Errors.sol";
import {LaunchHookEvents} from "../../src/interfaces/Events.sol";

contract GauntletTest is LaunchPoolBase {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;
    using CurrencyLibrary for Currency;

    address internal bob = address(0xB0B);
    address internal eve = address(0xE7E);
    uint256 internal nonce;

    function setUp() public override {
        super.setUp();
        _fund(alice);
        _fund(bob);
        _fund(eve);
    }

    // ---------------------------------------------------------------- helpers
    function _fund(address a) internal {
        quote.mint(a, 1e30);
        vm.startPrank(a);
        quote.approve(address(swapRouter), type(uint256).max);
        LaunchToken(launchToken).approve(address(swapRouter), type(uint256).max);
        vm.stopPrank();
    }

    function _buyDir(PoolKey memory k, address tok) internal pure returns (bool) {
        return Currency.unwrap(k.currency1) == tok; // quote is currency0 -> zeroForOne buys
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

    function _buy(address actor, uint256 amt) internal {
        _swap(key, actor, _buyDir(key, launchToken), -int256(amt));
    }

    function _sell(address actor, uint256 amt) internal {
        _swap(key, actor, !_buyDir(key, launchToken), -int256(amt));
    }

    function _booked(PoolId id) internal view returns (uint256 b, uint256 p) {
        (b, p) = hook.exposed_accrualTotals(id);
    }

    function _graduateBase() internal {
        _buy(bob, 12 ether);
        assertEq(uint256(hook.phaseOf(poolId)), uint256(ILaunchHook.Phase.Graduated), "setup: did not graduate");
    }

    function _params(uint96 target, uint128 supply, uint16 feeBps, uint16[4] memory buckets)
        internal
        view
        returns (ILaunchHook.LaunchParams memory p)
    {
        p.creator = creator;
        p.graduationTarget = target;
        p.curveSupply = supply;
        p.snipeWindow = 0;
        p.tradeFeeBps = feeBps;
        p.perWalletCapBps = 10_000;
        p.bucketBps = buckets;
    }

    function _std() internal pure returns (uint16[4] memory b) {
        b = [uint16(1500), 4500, 2500, 1500]; // the locked split (ruling 2026-10-31), fixture update gate round 2
    }

    function _launch(ILaunchHook.LaunchParams memory p) internal returns (address tok, PoolId id, PoolKey memory k) {
        nonce++;
        (tok, id) = factory.launch(Currency.wrap(address(quote)), string(abi.encodePacked("G", nonce)), "G", p);
        k = _keyFor(address(quote), tok);
    }

    function extLaunch(ILaunchHook.LaunchParams memory p) external returns (address t, PoolId i) {
        (t, i,) = _launch(p);
    }

    function extLaunchK(ILaunchHook.LaunchParams memory p) external returns (address t, PoolId i, PoolKey memory k) {
        (t, i, k) = _launch(p);
    }

    function _hookQuoteClaims() internal view returns (uint256) {
        return manager.balanceOf(address(hook), Currency.wrap(address(quote)).toId());
    }

    // ================================================================ G1. fee conservation per trade
    /// fee == bps of amount, and the booked buckets equal that fee (bonding buy, exact input)
    function testFuzz_G1_bondingBuyFeeEqualsBps(uint256 amt) public {
        amt = bound(amt, 1e9, 9 ether); // below the 10 ether target: no crossing
        (uint256 b0, uint256 p0) = _booked(poolId);
        uint256 q0 = quote.balanceOf(alice);
        _buy(alice, amt);
        (uint256 b1, uint256 p1) = _booked(poolId);
        uint256 fee = (amt * TRADE_FEE_BPS) / 10_000;
        assertEq(q0 - quote.balanceOf(alice), amt, "exact-input buy charged a different gross");
        assertApproxEqAbs(b1 - b0, fee, 1, "booked buckets != bps of amount");
        assertLe(p1 - p0, 1, "non-dust value routed to POL outside the snipe window");
    }

    /// per-bucket split equals the snapshotted bps (bucket shares sum to the fee)
    function testFuzz_G1_bucketsSumToFee(uint256 amt) public {
        amt = bound(amt, 1e12, 9 ether);
        _buy(alice, amt);
        uint256 fee = (amt * TRADE_FEE_BPS) / 10_000;
        uint16[4] memory bps = hook.exposed_bucketBps(poolId);
        uint256 creatorOwed = hook.claimableCreatorFee(poolId);
        uint256 t0 = quote.balanceOf(treasury);
        hook.sweepTreasury(poolId);
        uint256 toTreasury = quote.balanceOf(treasury) - t0;
        (uint256 total,) = _booked(poolId);
        assertApproxEqAbs(creatorOwed, (fee * bps[1]) / 10_000, 1, "creator bucket off");
        assertApproxEqAbs(toTreasury, (fee * bps[0]) / 10_000, 2, "treasury bucket off");
        assertApproxEqAbs(total, fee, 1, "buckets do not sum to fee");
    }

    /// graduated exact-input buy: fee == bps of amount
    function testFuzz_G1_graduatedBuyFeeEqualsBps(uint256 amt) public {
        _graduateBase();
        amt = bound(amt, 1e9, 5 ether);
        (uint256 b0,) = _booked(poolId);
        _buy(alice, amt);
        (uint256 b1,) = _booked(poolId);
        assertApproxEqAbs(b1 - b0, (amt * hook.GRADUATED_FEE_BPS()) / 10_000, 1, "graduated buy fee != bps"); // graduated rate 1.00%
    }

    /// CHAIR PROPERTY: post-graduation sells charge the hook fee. Expected to FAIL on this tree.
    function testFuzz_G1_graduatedSellChargesHookFee(uint256 frac) public {
        _graduateBase();
        uint256 bal = LaunchToken(launchToken).balanceOf(bob);
        uint256 amt = bound(frac, bal / 1000, bal / 10);
        (uint256 b0,) = _booked(poolId);
        _sell(bob, amt);
        (uint256 b1,) = _booked(poolId);
        assertGt(b1 - b0, 0, "FINDING: graduated sell booked zero hook fee");
    }

    /// CHAIR PROPERTY: a graduated BUY cannot dodge the fee by switching to exact-output. Expected to FAIL.
    function testFuzz_G1_graduatedExactOutputBuyChargesFee(uint256 out) public {
        _graduateBase();
        out = bound(out, 1 ether, 1000 ether); // tokens out
        (uint256 b0,) = _booked(poolId);
        uint256 q0 = quote.balanceOf(alice);
        _swap(key, alice, _buyDir(key, launchToken), int256(out));
        (uint256 b1,) = _booked(poolId);
        assertGt(q0 - quote.balanceOf(alice), 0, "exact-output buy paid nothing at all");
        assertGt(b1 - b0, 0, "FINDING: exact-output graduated buy booked zero hook fee");
    }

    /// bonding exact-output buy: must either revert, or leave slot0 at the curve terminal price
    function testFuzz_G1_bondingExactOutputIsSafe(uint256 out) public {
        out = bound(out, 1e15, 1e24);
        (uint160 sqrtBefore,,,) = manager.getSlot0(poolId);
        uint256 q0 = quote.balanceOf(alice);
        uint256 t0 = LaunchToken(launchToken).balanceOf(alice);
        bool ok = true;
        try this.extSwap(key, alice, _buyDir(key, launchToken), int256(out)) {}
        catch {
            ok = false;
        }
        if (ok) {
            (uint160 sqrtAfter,,,) = manager.getSlot0(poolId);
            emit log_named_uint("exact-out requested", out);
            emit log_named_uint("tokens received", LaunchToken(launchToken).balanceOf(alice) - t0);
            emit log_named_uint("quote paid", q0 - quote.balanceOf(alice));
            assertEq(sqrtAfter, sqrtBefore, "FINDING: exact-output bonding buy moved slot0 off the terminal price");
        }
    }

    // ================================================================ G2. graduation flips exactly once, never reverts
    function testFuzz_G2_graduationNeverRevertsAcrossShapes(uint96 target, uint128 supply, uint256 over) public {
        target = uint96(bound(target, 1e15, 1e24));
        supply = uint128(bound(supply, 1e21, 1e30));
        over = bound(over, 0, 3);
        ILaunchHook.LaunchParams memory p = _params(target, supply, 200, _std());
        address tok;
        PoolId id;
        bool launched;
        try this.extLaunch(p) returns (address t, PoolId i) {
            tok = t;
            id = i;
            launched = true;
        } catch {}
        vm.assume(launched); // a launch-time refusal (degenerate curve) is a correct refusal, not a flip failure
        PoolKey memory k = _keyFor(address(quote), tok);
        uint256 gross = uint256(target) * (2 + over);
        _swap(k, alice, _buyDir(k, tok), -int256(gross)); // a revert here = a launch that can never graduate
        assertEq(uint256(hook.phaseOf(id)), uint256(ILaunchHook.Phase.Graduated), "crossing buy did not graduate");
        assertTrue(LaunchToken(tok).mintRenounced(), "mint not renounced at flip");
    }

    /// stateful sequence: phase monotone, Graduated emitted exactly once, supply frozen after the flip,
    /// and escrow solvency during bonding after every step (buys, sells, claims, sweeps interleaved).
    function testFuzz_G2_sequenceFlipOnceAndSolvent(uint256[16] memory ops) public {
        vm.recordLogs();
        uint256 flips;
        uint256 supplyAtFlip;
        address[3] memory actors = [alice, bob, eve];
        for (uint256 i = 0; i < ops.length; i++) {
            address a = actors[ops[i] % 3];
            uint256 kind = (ops[i] >> 8) % 4;
            uint256 mag = ops[i] >> 16;
            ILaunchHook.Phase before = hook.phaseOf(poolId);
            if (kind <= 1) {
                _buy(a, bound(mag, 1e12, 4 ether));
            } else if (kind == 2) {
                uint256 bal = LaunchToken(launchToken).balanceOf(a);
                if (bal == 0) continue;
                _sell(a, bound(mag, 1, bal));
            } else {
                if (hook.claimableCreatorFee(poolId) > 0) {
                    vm.prank(creator);
                    hook.claimCreatorFee(poolId);
                }
                try hook.sweepTreasury(poolId) {} catch {} // NothingToClaim on a zero sweep is benign
            }
            ILaunchHook.Phase afterP = hook.phaseOf(poolId);
            assertGe(uint256(afterP), uint256(before), "phase went backwards");
            if (before == ILaunchHook.Phase.Bonding && afterP == ILaunchHook.Phase.Graduated) {
                flips++;
                supplyAtFlip = LaunchToken(launchToken).totalSupply();
            }
            if (afterP == ILaunchHook.Phase.Graduated) {
                assertEq(LaunchToken(launchToken).totalSupply(), supplyAtFlip, "supply moved after flip");
            } else {
                (uint256 raised,) = hook.progressOf(poolId);
                (, uint256 pol) = _booked(poolId);
                assertGe(_hookQuoteClaims(), raised + pol, "INSOLVENT: hook claims < escrow + POL accrual");
            }
        }
        assertLe(flips, 1, "flipped more than once");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 gradEvents;
        for (uint256 j = 0; j < logs.length; j++) {
            if (
                logs[j].topics.length > 1 && logs[j].topics[0] == LaunchHookEvents.Graduated.selector
                    && logs[j].topics[1] == PoolId.unwrap(poolId)
            ) gradEvents++;
        }
        assertEq(gradEvents, flips, "Graduated event count != observed flips");
    }

    /// drain: after trading through graduation, creator claim and treasury sweep both pay in full
    function testFuzz_G2b_allPullsSucceedAfterTrading(uint256 a1, uint256 a2, uint256 a3) public {
        _buy(alice, bound(a1, 1e15, 4 ether));
        _sell(alice, LaunchToken(launchToken).balanceOf(alice) / 2);
        _graduateBase();
        _buy(eve, bound(a2, 1e15, 4 ether));
        _sell(eve, bound(a3, 1, LaunchToken(launchToken).balanceOf(eve)));
        uint256 c = hook.claimableCreatorFee(poolId);
        vm.prank(creator);
        hook.claimCreatorFee(poolId);
        assertEq(quote.balanceOf(creator), c, "creator payout != claimable");
        hook.sweepTreasury(poolId);
    }

    /// measurement: value booked to buckets that no function can ever pay out (bucket 3 sink and
    /// orphaned rewards). Logs the claims left after every payable pull has been drained.
    function test_G2c_measure_strandedAfterFullDrain() public {
        _buy(alice, 4 ether);
        _sell(alice, LaunchToken(launchToken).balanceOf(alice) / 2);
        _graduateBase();
        _buy(eve, 4 ether);
        vm.prank(creator);
        hook.claimCreatorFee(poolId);
        hook.sweepTreasury(poolId);
        (uint256 booked,) = _booked(poolId);
        emit log_named_uint("booked buckets total (wei)", booked);
        emit log_named_uint("hook quote claims left after creator+treasury drain (wei)", _hookQuoteClaims());
    }

    // ================================================================ G3. splitter
    function testFuzz_G3_factoryRejectsSplitNot100(uint16[4] memory b) public {
        uint256 sum = uint256(b[0]) + b[1] + b[2] + b[3];
        ILaunchHook.LaunchParams memory p = _params(uint96(TARGET), uint128(CURVE_SUPPLY), 200, b);
        // Gate round 2: a split summing to 100% is still refused unless it IS the locked split.
        bool locked = b[0] == 1500 && b[1] == 4500 && b[2] == 2500 && b[3] == 1500;
        if (sum != 10_000 || !locked) {
            vm.expectRevert(LaunchHookErrors.InvalidBucketSplit.selector);
            this.extLaunch(p);
        } else {
            this.extLaunch(p);
        }
    }

    /// CHAIR PROPERTY: the split is enforced, not caller-supplied. Expected to FAIL on this tree:
    /// any caller launches with a 0% treasury / 100% creator split and a 90% trade fee.
    function test_G3_splitIsEnforcedNotCallerSupplied() public {
        ILaunchHook.LaunchParams memory p =
            _params(uint96(TARGET), uint128(CURVE_SUPPLY), 9000, [uint16(0), 10_000, 0, 0]);
        vm.prank(eve);
        try this.extLaunch(p) returns (address tok, PoolId id) {
            PoolKey memory k = _keyFor(address(quote), tok);
            _swap(k, alice, _buyDir(k, tok), -int256(1 ether));
            emit log_named_uint("creator claimable after a 1 ether buy (wei)", hook.claimableCreatorFee(id));
            fail(); // FINDING: hostile split and 90% fee accepted and live
        } catch {}
    }

    // ================================================================ G4. no mint path outside the hook
    function testFuzz_G4_noOutsideMint(address who, uint256 amt) public {
        vm.assume(who != address(hook));
        vm.startPrank(who);
        vm.expectRevert(LaunchHookErrors.MintNotAuthorized.selector);
        LaunchToken(launchToken).mint(who, amt);
        vm.expectRevert(LaunchHookErrors.MintNotAuthorized.selector);
        LaunchToken(launchToken).burnFrom(alice, 0);
        vm.expectRevert(LaunchHookErrors.MintNotAuthorized.selector);
        LaunchToken(launchToken).renounceMint();
        vm.stopPrank();
    }

    function test_G4_noMintAfterGraduation() public {
        _graduateBase();
        vm.prank(address(hook));
        vm.expectRevert(LaunchHookErrors.MintRenounced.selector);
        LaunchToken(launchToken).mint(alice, 1);
    }

    function test_G4_tokenCannotBeReinitialized() public {
        vm.expectRevert();
        LaunchToken(launchToken).initialize("X", "X", eve);
        vm.expectRevert();
        LaunchToken(tokenImpl).initialize("X", "X", eve);
    }

    function test_G4_measure_hookKeepsBurnAfterRenounce() public {
        _graduateBase();
        uint256 bal = LaunchToken(launchToken).balanceOf(bob);
        vm.prank(address(hook));
        LaunchToken(launchToken).burnFrom(bob, bal); // succeeds: burn authority survives renounce
        assertEq(LaunchToken(launchToken).balanceOf(bob), 0);
    }

    // ================================================================ G5. pause: blocks launches, never withdrawals
    function test_G5_pauseBlocksLaunchesNotWithdrawals() public {
        _buy(alice, 3 ether);
        _sell(alice, LaunchToken(launchToken).balanceOf(alice) / 3);
        vm.prank(pauseGuardian);
        hook.pauseNewLaunches(7 days);

        ILaunchHook.LaunchParams memory p = _params(uint96(TARGET), uint128(CURVE_SUPPLY), 200, _std());
        vm.expectRevert(LaunchHookErrors.NewLaunchesArePaused.selector);
        this.extLaunch(p);

        _sell(alice, LaunchToken(launchToken).balanceOf(alice) / 2);
        uint256 owed = hook.claimableCreatorFee(poolId);
        assertGt(owed, 0, "nothing accrued to test with");
        vm.prank(creator);
        hook.claimCreatorFee(poolId);
        assertEq(quote.balanceOf(creator), owed, "creator withdrawal blocked or short during pause");
        uint256 t0 = quote.balanceOf(treasury);
        hook.sweepTreasury(poolId);
        assertGt(quote.balanceOf(treasury), t0, "treasury sweep blocked during pause");
        _graduateBase(); // graduation proceeds under pause
        _sell(bob, LaunchToken(launchToken).balanceOf(bob) / 2); // graduated exit under pause
    }

    function test_G5_measure_pauseIsRenewableWithoutLimit() public {
        vm.startPrank(pauseGuardian);
        hook.pauseNewLaunches(7 days);
        vm.warp(block.timestamp + 6 days);
        hook.pauseNewLaunches(7 days);
        vm.warp(block.timestamp + 6 days);
        hook.pauseNewLaunches(7 days);
        vm.stopPrank();
        vm.warp(block.timestamp + 6 days); // day 18 since the first pause
        ILaunchHook.LaunchParams memory p = _params(uint96(TARGET), uint128(CURVE_SUPPLY), 200, _std());
        vm.expectRevert(LaunchHookErrors.NewLaunchesArePaused.selector);
        this.extLaunch(p);
    }

    function testFuzz_G5_onlyGuardianPauses(address who) public {
        vm.assume(who != pauseGuardian);
        vm.prank(who);
        vm.expectRevert(LaunchHookErrors.NotAuthorizedToUnpause.selector);
        hook.pauseNewLaunches(1);
    }

    // ================================================================ G6. TVL caps (expected absent)
    /// CHAIR PROPERTY: a per-pool TVL cap exists. Expected to FAIL.
    function test_G6_perPoolTvlCapExists() public {
        ILaunchHook.LaunchParams memory p =
            _params(uint96(1_000_000 ether), uint128(1_000_000_000 ether), 200, _std());
        (address tok, PoolId id, PoolKey memory k) = this.extLaunchK(p);
        _swap(k, alice, _buyDir(k, tok), -int256(500_000 ether));
        (uint256 raised,) = hook.progressOf(id);
        emit log_named_uint("quote escrowed in one pool, no cap hit (wei)", raised);
        assertLt(raised, 400_000 ether, "FINDING: no per-pool TVL cap");
    }

    /// CHAIR PROPERTY: a global TVL cap exists. Expected to FAIL.
    function test_G6_globalTvlCapExists() public {
        uint256 total;
        for (uint256 i = 0; i < 5; i++) {
            ILaunchHook.LaunchParams memory p =
                _params(uint96(1_000_000 ether), uint128(1_000_000_000 ether), 200, _std());
            (address tok, PoolId id, PoolKey memory k) = this.extLaunchK(p);
            _swap(k, alice, _buyDir(k, tok), -int256(200_000 ether));
            (uint256 r,) = hook.progressOf(id);
            total += r;
        }
        emit log_named_uint("quote escrowed across 5 pools (wei)", total);
        assertLt(total, 900_000 ether, "FINDING: no global TVL cap");
    }

    // ================================================================ T. threat-model probes
    /// T5: anyone can launch naming any creator, and squat that creator's (name, symbol) address.
    function test_T5_measure_launchSquatting() public {
        address victim = address(0x5EED);
        ILaunchHook.LaunchParams memory p = _params(uint96(TARGET), uint128(CURVE_SUPPLY), 200, _std());
        p.creator = victim;
        vm.prank(eve);
        factory.launch(Currency.wrap(address(quote)), "Victim", "VIC", p);
        vm.prank(victim);
        vm.expectRevert();
        factory.launch(Currency.wrap(address(quote)), "Victim", "VIC", p);
    }

    /// T6: tradeFeeBps above the derived snipe start (9473) bricks swaps inside the snipe window.
    ///     GATE ROUND 2 (2026-11-02): the fee is locked in the hook (CURVE_FEE_BPS = 200), so the
    ///     bricking launch can no longer be constructed. The measurement now proves the closure at
    ///     both ends: the 9600 launch is refused at the entry point, and a launch on the locked rate
    ///     with the same 100-block window trades inside the window.
    function test_T6_measure_feeAboveSnipeStartBricksWindow() public {
        ILaunchHook.LaunchParams memory p = _params(uint96(TARGET), uint128(CURVE_SUPPLY), 9600, _std());
        p.snipeWindow = 100;
        vm.expectRevert(LaunchHookErrors.FeeNotLocked.selector);
        this.extLaunchK(p);

        p.tradeFeeBps = 200;
        (address tok,, PoolKey memory k) = this.extLaunchK(p);
        uint256 before = LaunchToken(tok).balanceOf(alice);
        this.extSwap(k, alice, _buyDir(k, tok), -int256(1 ether)); // inside the window, not bricked
        assertGt(LaunchToken(tok).balanceOf(alice), before, "a locked-rate launch is bricked in its window");
    }

    /// T3: bucket 3 (participation, 25%) is metered to the ROUTER for every routed trade. The real
    /// traders have zero score and cannot claim; the router contract has no claim call. Stranded.
    function test_T3_measure_rewardsMeteredToRouterAreUnclaimableByTraders() public {
        _buy(alice, 4 ether);
        _buy(eve, 2 ether);
        vm.prank(alice);
        try hook.claimRewards(poolId, hook.currentEpoch(poolId)) { emit log("alice claimRewards: SUCCEEDED"); }
        catch { emit log("alice claimRewards: REVERTED"); }
        emit log_named_uint("router (PoolSwapTest) claimable rewards, epoch now (wei)",
            hook.claimableRewards(poolId, address(swapRouter), hook.currentEpoch(poolId)));
        emit log_named_uint("alice claimable rewards, epoch now (wei)",
            hook.claimableRewards(poolId, alice, hook.currentEpoch(poolId)));
    }

    /// T7: does a bonding exact-output buy ever SUCCEED? Fixed sizes, outcome logged.
    function test_T7_measure_bondingExactOutputOutcome() public {
        uint256[3] memory outs = [uint256(1e18), 1_000 ether, 100_000 ether];
        for (uint256 i = 0; i < 3; i++) {
            try this.extSwap(key, alice, _buyDir(key, launchToken), int256(outs[i])) {
                emit log_named_uint("exact-out bonding buy SUCCEEDED for tokens", outs[i]);
            } catch (bytes memory r) {
                emit log_named_uint("exact-out bonding buy REVERTED for tokens", outs[i]);
                emit log_named_bytes("revert data", r);
            }
        }
    }
}
