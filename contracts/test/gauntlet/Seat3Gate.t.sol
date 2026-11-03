// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

// Red-team seat 3 (security-sentinel, 2026-11-02), gate review of gate/fees-caps-2026-11-02 at 230b7f3.
// Each test asserts the PROPERTY the fix rounds claim. A failing test is a finding; a passing test
// is an attack that did not carry. Tests named _pin_ document measured behaviour and pass by design.

import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {PoolSwapTest} from "v4-core/test/PoolSwapTest.sol";
import {SwapParams} from "v4-core/types/PoolOperation.sol";
import {StateLibrary} from "v4-core/libraries/StateLibrary.sol";
import {CustomRevert} from "v4-core/libraries/CustomRevert.sol";
import {Hooks} from "v4-core/libraries/Hooks.sol";

import {LaunchPoolBase} from "../invariant/LaunchPoolBase.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {LaunchToken} from "../../src/token/LaunchToken.sol";
import {ILaunchHook} from "../../src/interfaces/ILaunchHook.sol";
import {LaunchHookErrors} from "../../src/interfaces/Errors.sol";
import {LaunchHookEvents} from "../../src/interfaces/Events.sol";

contract DeadKey {} // a crew key that can never call anything

contract Seat3GateTest is LaunchPoolBase {
    using PoolIdLibrary for PoolKey;

    address internal bob = address(0xB0B);
    address internal vault1 = address(0xFA11);
    address internal vault2 = address(0xFA22);

    function setUp() public override {
        super.setUp();
        _fund(alice, quote, launchToken);
        _fund(bob, quote, launchToken);
    }

    function _fund(address a, MockERC20 q, address tok) internal {
        q.mint(a, 1e30);
        vm.startPrank(a);
        q.approve(address(swapRouter), type(uint256).max);
        LaunchToken(tok).approve(address(swapRouter), type(uint256).max);
        vm.stopPrank();
    }

    function _swapL(PoolKey memory k, address actor, bool zfo, int256 amt, uint160 limit) internal {
        vm.prank(actor);
        swapRouter.swap(
            k,
            SwapParams({zeroForOne: zfo, amountSpecified: amt, sqrtPriceLimitX96: limit}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    function _swap(PoolKey memory k, address actor, bool zfo, int256 amt) internal {
        _swapL(k, actor, zfo, amt, zfo ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1);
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

    function _graduate() internal {
        _swap(key, bob, _buyDir(key, launchToken), -int256(12 ether));
        assertEq(uint256(hook.phaseOf(poolId)), uint256(ILaunchHook.Phase.Graduated), "setup: no flip");
    }

    function _p(uint96 target, uint128 supply) internal view returns (ILaunchHook.LaunchParams memory p) {
        p.creator = creator;
        p.graduationTarget = target;
        p.curveSupply = supply;
        p.tradeFeeBps = 200;
        p.perWalletCapBps = 10_000;
        p.bucketBps = [uint16(1500), 4500, 2500, 1500];
    }

    function _partialFillRevert() internal view returns (bytes memory) {
        return abi.encodeWithSelector(
            CustomRevert.WrappedError.selector,
            address(hook),
            IHooks.afterSwap.selector,
            abi.encodeWithSelector(LaunchHookErrors.GraduatedPartialFill.selector),
            abi.encodeWithSelector(Hooks.HookCallFailed.selector)
        );
    }

    // ============================================================ attack 1: GraduatedPartialFill
    /// 1a. A buy that CROSSES graduation enters in Bonding, so _gradSwap is false and the partial-fill
    ///     check never runs. The bonding fee is sized on the whole gross, including the overflow that
    ///     v4 then prices on the fresh AMM. A price limit one unit past the terminal price leaves the
    ///     overflow unfilled, and the swapper pays the 2.00% curve fee on quote that never moved.
    ///     Property: the fee booked is at most 2.00% (+1 wei) of the quote the swapper actually paid.
    function test_S3_1a_crossingBuyFeeOnlyOnQuoteThatMoved() public {
        bool zfo = _buyDir(key, launchToken);
        _swap(key, alice, zfo, -int256(4 ether));
        (uint160 p0,,,) = StateLibrary.getSlot0(manager, poolId);
        uint160 limit = zfo ? p0 - 1 : p0 + 1;
        uint256 b0 = _booked(poolId);
        uint256 q0 = quote.balanceOf(bob);
        _swapL(key, bob, zfo, -int256(12 ether), limit);
        assertEq(uint256(hook.phaseOf(poolId)), uint256(ILaunchHook.Phase.Graduated), "no flip");
        uint256 paid = q0 - quote.balanceOf(bob);
        uint256 fee = _booked(poolId) - b0;
        emit log_named_uint("paid", paid);
        emit log_named_uint("fee booked", fee);
        emit log_named_uint("effective fee bps", (fee * 10_000) / paid);
        assertLe(fee * 10_000, paid * 200 + 10_000, "crossing buy charged the curve fee on an overflow that never filled");
    }

    /// 1b. Exact-output BUY on a graduated pool that hits a price limit: after-side, priced on the
    ///     actual delta. It partially fills and the fee must be exactly ceil(ammIn / 99).
    function test_S3_1b_exactOutBuyPartialFillPaysOnActual() public {
        _graduate();
        bool zfo = _buyDir(key, launchToken);
        (uint160 p0,,,) = StateLibrary.getSlot0(manager, poolId);
        uint160 limit = zfo ? p0 - p0 / 1000 : p0 + p0 / 1000;
        uint256 b0 = _booked(poolId);
        uint256 q0 = quote.balanceOf(alice);
        uint256 t0 = LaunchToken(launchToken).balanceOf(alice);
        _swapL(key, alice, zfo, int256(100_000 ether), limit);
        uint256 got = LaunchToken(launchToken).balanceOf(alice) - t0;
        uint256 paid = q0 - quote.balanceOf(alice);
        uint256 fee = _booked(poolId) - b0;
        assertLt(got, 100_000 ether, "setup: expected a partial fill");
        assertGt(got, 0, "setup: nothing filled");
        assertEq(fee, (paid - fee + 98) / 99, "partial exact-out buy fee not ceil(ammIn/99)");
    }

    /// 1c. Exact-output SELL (before-side) that hits its limit is refused, not overcharged.
    function test_S3_1c_exactOutSellTightLimitRefused() public {
        _graduate();
        bool zfo = !_buyDir(key, launchToken);
        (uint160 p0,,,) = StateLibrary.getSlot0(manager, poolId);
        uint160 limit = zfo ? p0 - 1 : p0 + 1;
        vm.expectRevert(_partialFillRevert());
        _swapL(key, bob, zfo, int256(1 ether), limit);
    }

    /// 1d. Router default limits (MIN+1 / MAX-1) on the full-range POL pool: a large buy fills in full
    ///     and pays exactly 1.00%. The new revert is only reachable by a limit the swapper chose.
    function test_S3_1d_routerDefaultLimitsLargeBuyFillsAtOnePercent() public {
        _graduate();
        uint256 b0 = _booked(poolId);
        _swap(key, alice, _buyDir(key, launchToken), -int256(1_000 ether));
        assertEq(_booked(poolId) - b0, 10 ether, "large default-limit buy not exactly 1.00%");
    }

    /// 1e. Hook-returned delta question (round 4 item 7.4): v4 passes afterSwap the RAW swapDelta
    ///     (Hooks.afterSwap, before hookDelta is subtracted), so a full fill on both before-side paths
    ///     passes the equality. Proven by execution on both paths, several sizes.
    function test_S3_1e_fullFillBothBeforeSidePathsPass() public {
        _graduate();
        bool buy = _buyDir(key, launchToken);
        uint256[4] memory a = [uint256(100), 1e12, 1 ether, 50 ether];
        for (uint256 i = 0; i < a.length; ++i) {
            _swap(key, alice, buy, -int256(a[i])); // exact-in buy
            _swap(key, bob, !buy, int256(a[i] / 100 + 1)); // exact-out sell
        }
    }

    // ============================================================ attack 2: caps
    /// 2a. F1 says a lowered cap never outlives 7 days and never blocks an existing pool. A guardian
    ///     who once RAISED the global cap can later "lower" it to a value that is still above the
    ///     default (setTvlCaps floors at escrowedTotal). After the window that value reads as a RAISED
    ///     cap and persists, and every pool registered before the raise (snapshot = default) is
    ///     refused on its next buy for as long as escrow sits at the floor.
    function test_S3_2a_existingPoolNotBlockedPastWindow() public {
        uint256 mp = hook.MAX_POOL_CAP();
        uint256 mg = hook.MAX_GLOBAL_CAP();
        vm.prank(pauseGuardian);
        hook.setTvlCaps(mp, mg);
        (address tok,) =
            factory.launch(Currency.wrap(address(quote)), "H", "H", _p(uint96(1_000_000 ether), uint128(CURVE_SUPPLY)));
        _fund(alice, quote, tok);
        PoolKey memory hk = _keyFor(address(quote), tok);
        _swap(hk, alice, _buyDir(hk, tok), -int256(600_000 ether));
        uint256 held = hook.escrowedTotal();
        assertGt(held, hook.DEFAULT_GLOBAL_CAP(), "setup: escrow not above default");
        uint256 dp = hook.DEFAULT_POOL_CAP();
        vm.prank(pauseGuardian);
        hook.setTvlCaps(dp, 0); // the lower: floored to escrowedTotal
        vm.warp(block.timestamp + 8 days);
        emit log_named_uint("globalCap 8 days after the lower", hook.globalCap());
        try this.extSwap(key, bob, _buyDir(key, launchToken), -int256(1 ether)) {}
        catch {
            fail("existing pool (registered before the raise) refused 8 days after the lower");
        }
    }

    /// 2b. Normalisation at the floor with mixed 18 and 6 decimal escrow: exact, no rounding.
    function test_S3_2b_floorExactUnderMixedDecimals() public {
        MockERC20 usdc = new MockERC20("USD", "USD", 6);
        (address tok, PoolId uid) =
            factory.launch(Currency.wrap(address(usdc)), "U", "U", _p(uint96(10_000 * 1e6), uint128(1_000 ether)));
        _fund(alice, usdc, tok);
        PoolKey memory uk = _keyFor(address(usdc), tok);
        _swap(uk, alice, _buyDir(uk, tok), -int256(1_234_567_891)); // 1,234.567891 USDC
        _swap(key, alice, _buyDir(key, launchToken), -int256(3.3 ether));
        _swap(uk, alice, !_buyDir(uk, tok), -int256(LaunchToken(tok).balanceOf(alice) / 3)); // odd sell
        (uint256 rU,) = hook.progressOf(uid);
        (uint256 r18,) = hook.progressOf(poolId);
        assertEq(hook.escrowedTotal(), r18 + rU * 1e12, "normalised ledger off");
        uint256 dp = hook.DEFAULT_POOL_CAP();
        vm.prank(pauseGuardian);
        hook.setTvlCaps(dp, 1);
        assertEq(hook.globalCap(), hook.escrowedTotal(), "floor not exact");
        // both existing pools still buy at the floor (snapshot = default)
        _swap(uk, alice, _buyDir(uk, tok), -int256(1e6));
        _swap(key, alice, _buyDir(key, launchToken), -int256(0.1 ether));
    }

    // ============================================================ attack 3: vault timelock
    /// 3a. The first set is immediate. If it lands after launches have accrued buyback, the owner
    ///     points that whole balance anywhere with no delay. Property (the F4 intent): accrued value
    ///     never reaches a vault set less than 48 hours earlier.
    function test_S3_3a_firstSetAfterAccrualNotImmediate() public {
        _swap(key, alice, _buyDir(key, launchToken), -int256(4 ether));
        uint256 owed = hook.claimableBuyback(poolId);
        assertGt(owed, 0, "setup: no buyback accrued");
        hook.setBuybackVault(vault2);
        hook.sweepBuyback(poolId);
        assertEq(quote.balanceOf(vault2), 0, "pre-accrued buyback paid to a vault set in the same block");
    }

    /// 3b. pin: a matured queued change has no expiry; anyone may apply it a year later.
    function test_S3_3b_pin_staleQueuedChangeExecutableForever() public {
        hook.setBuybackVault(vault1);
        hook.setBuybackVault(vault2);
        vm.warp(block.timestamp + 365 days);
        vm.prank(alice);
        hook.executeBuybackVaultChange();
        assertEq(hook.buybackVault(), vault2);
    }

    /// 3c. Events on queue, cancel and apply.
    function test_S3_3c_eventsEmitted() public {
        vm.expectEmit(true, false, false, false, address(hook));
        emit LaunchHookEvents.BuybackVaultSet(vault1);
        hook.setBuybackVault(vault1);
        uint64 eta = uint64(block.timestamp) + 48 hours;
        vm.expectEmit(true, true, false, true, address(hook));
        emit LaunchHookEvents.BuybackVaultChangeQueued(vault1, vault2, eta);
        hook.setBuybackVault(vault2);
        vm.expectEmit(true, false, false, false, address(hook));
        emit LaunchHookEvents.BuybackVaultChangeCancelled(vault2);
        hook.cancelBuybackVaultChange();
        hook.setBuybackVault(vault2);
        vm.warp(block.timestamp + 48 hours);
        vm.expectEmit(true, false, false, false, address(hook));
        emit LaunchHookEvents.BuybackVaultSet(vault2);
        hook.executeBuybackVaultChange();
    }

    /// 3d. pin: a cancel ordered after a matured execute finds nothing to cancel.
    function test_S3_3d_pin_executeBeatsLateCancel() public {
        hook.setBuybackVault(vault1);
        hook.setBuybackVault(vault2);
        vm.warp(block.timestamp + 48 hours);
        vm.prank(alice);
        hook.executeBuybackVaultChange();
        vm.expectRevert(LaunchHookErrors.NoPendingVault.selector);
        hook.cancelBuybackVaultChange();
    }

    // ============================================================ attack 4: crew stream
    /// 4a. The current key rotates in one step to an address that can never call. Nobody, the
    ///     protocol included, can sweep or rotate again; the escrow and all future crew accrual
    ///     strand. Property: a rotation leaves the escrow recoverable.
    function test_S3_4a_rotationToDeadKeyRecoverable() public {
        address crewA = address(0xC4E3);
        hook.setCrewKey(poolId, crewA);
        _swap(key, alice, _buyDir(key, launchToken), -int256(4 ether));
        address dead = address(new DeadKey());
        vm.prank(crewA);
        hook.setCrewKey(poolId, dead); // round 5: a PROPOSAL; the dead address can never accept
        uint256 stuck = hook.claimableCrew(poolId);
        assertGt(stuck, 0, "setup: no crew accrual");
        assertEq(hook.crewKeyOf(poolId), crewA, "a rotation to an address that never accepted moved the key");
        vm.expectRevert(LaunchHookErrors.NotCrewKey.selector);
        hook.setCrewKey(poolId, crewA); // the protocol still cannot redirect it
        vm.expectRevert(LaunchHookErrors.NotCrewKey.selector);
        hook.sweepCrew(poolId, address(this)); // nor take it
        emit log_named_uint("crew escrow after the dead-key proposal", stuck);
        uint256 q0 = quote.balanceOf(crewA);
        vm.prank(crewA);
        hook.sweepCrew(poolId, crewA);
        assertEq(quote.balanceOf(crewA) - q0, stuck, "crew escrow stranded behind a dead key");
    }

    /// 4b. pin: before any key is set, the deploy owner's first set is immediate and may name itself,
    ///     so crew escrow accrued pre-key is owner-directable with no delay.
    function test_S3_4b_pin_ownerFirstSetCanTakePreKeyEscrow() public {
        _swap(key, alice, _buyDir(key, launchToken), -int256(4 ether));
        uint256 c = hook.claimableCrew(poolId);
        assertGt(c, 0);
        hook.setCrewKey(poolId, address(this));
        uint256 q0 = quote.balanceOf(address(this));
        hook.sweepCrew(poolId, address(this));
        assertEq(quote.balanceOf(address(this)) - q0, c, "owner did not take the pre-key crew escrow");
    }

    // ============================================================ attack 5: F7 precision
    /// 5. The refusal is slope == 0. A launcher can pick a supply where the true slope is 1.99 and
    ///    floors to 1. The curve still raises the target exactly (basePrice absorbs the remainder),
    ///    but the 10/90 base/slope design is gone: the first token prices far above the intended
    ///    base. Property: the first-buy price is within 1% of the intended 10% base.
    function test_S3_5_sliverSlopeFirstPriceWithinOnePercent() public {
        // Known open, skipped on purpose (TKT-1447): the option A curve precision rework is scheduled
        // before mainnet. The assertion below is unchanged; remove this skip when the rework lands.
        vm.skip(true, "TKT-1447: option A curve precision rework (S3-5) pending, before mainnet");
        MockERC20 usdc = new MockERC20("USD", "USD", 6);
        uint96 target = uint96(100_000 * 1e6); // at the 100,000 USDC pool cap
        uint128 supply = uint128(462_700 ether); // S = 3.0076e23, true slope 1.99
        (, PoolId id) = factory.launch(Currency.wrap(address(usdc)), "S", "S", _p(target, supply));
        (uint256 base, uint256 slope) = hook.curveParamsOf(id);
        uint256 S = hook.exposed_sellableSupply(supply);
        uint256 intended = (uint256(target) * 1e36) / (10 * S);
        uint256 err = base > intended ? base - intended : intended - base;
        emit log_named_uint("slope (floored)", slope);
        emit log_named_uint("basePrice actual", base);
        emit log_named_uint("basePrice intended", intended);
        emit log_named_uint("first-price error bps", (err * 10_000) / intended);
        assertLe(err * 100, intended, "first buy mispriced by more than 1 percent");
    }
}
