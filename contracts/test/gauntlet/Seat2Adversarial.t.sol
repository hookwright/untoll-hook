// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

// Seat 2 red team (code-reviewer, 2026-11-02). Scratch clone only. Each test asserts the property the
// gate claims; a failing test is a finding.

import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {LPFeeLibrary} from "v4-core/libraries/LPFeeLibrary.sol";
import {PoolSwapTest} from "v4-core/test/PoolSwapTest.sol";
import {SwapParams} from "v4-core/types/PoolOperation.sol";

import {LaunchPoolBase} from "../invariant/LaunchPoolBase.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {LaunchToken} from "../../src/token/LaunchToken.sol";
import {TokenFactory} from "../../src/token/TokenFactory.sol";
import {LaunchHook} from "../../src/LaunchHook.sol";
import {ILaunchHook} from "../../src/interfaces/ILaunchHook.sol";
import {LaunchHookErrors} from "../../src/interfaces/Errors.sol";

contract ReenteringCrew {
    LaunchHook public hook;
    PoolId public id;
    bool public reentryAttempted;
    bool public reentrySucceeded;

    constructor(LaunchHook h) {
        hook = h;
    }

    function arm(PoolId i) external {
        id = i;
    }

    function sweep() external {
        hook.sweepCrew(id, address(this));
    }

    receive() external payable {
        if (!reentryAttempted) {
            reentryAttempted = true;
            try hook.sweepCrew(id, address(this)) {
                reentrySucceeded = true;
            } catch {}
        }
    }
}

contract Seat2AdversarialTest is LaunchPoolBase {
    using PoolIdLibrary for PoolKey;

    address internal bob = address(0xB0B);

    function setUp() public override {
        super.setUp();
        _fund(alice);
        _fund(bob);
    }

    function _fund(address a) internal {
        quote.mint(a, 1e30);
        vm.deal(a, 1e30);
        vm.startPrank(a);
        quote.approve(address(swapRouter), type(uint256).max);
        LaunchToken(launchToken).approve(address(swapRouter), type(uint256).max);
        vm.stopPrank();
    }

    function _swap(PoolKey memory k, address actor, bool zfo, int256 amt, uint256 value) internal {
        uint160 limit = zfo ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;
        vm.prank(actor);
        swapRouter.swap{value: value}(
            k,
            SwapParams({zeroForOne: zfo, amountSpecified: amt, sqrtPriceLimitX96: limit}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    function extSwap(PoolKey memory k, address actor, bool zfo, int256 amt) external {
        _swap(k, actor, zfo, amt, 0);
    }

    function _buyDir(PoolKey memory k, address tok) internal pure returns (bool) {
        return Currency.unwrap(k.currency1) == tok;
    }

    function _booked(PoolId id) internal view returns (uint256 b) {
        (b,) = hook.exposed_accrualTotals(id);
    }

    function _graduate() internal {
        _swap(key, bob, _buyDir(key, launchToken), -int256(12 ether), 0);
        assertEq(uint256(hook.phaseOf(poolId)), uint256(ILaunchHook.Phase.Graduated), "setup: no flip");
    }

    function _p() internal view returns (ILaunchHook.LaunchParams memory p) {
        p.creator = creator;
        p.graduationTarget = uint96(TARGET);
        p.curveSupply = uint128(CURVE_SUPPLY);
        p.tradeFeeBps = 200;
        p.perWalletCapBps = 10_000;
        p.bucketBps = [uint16(1500), 4500, 2500, 1500];
    }

    // ATTACK 1: the guardian cap setter as an UNBOUNDED, non-expiring freeze of bonding buys on
    // EXISTING launches. Spec 3.3 and M4: the guardian pauses NEW launches only, bounded at 7 days,
    // existing launches keep trading and can graduate. Property: 30 days later a buy still clears.
    function test_A1_guardianCannotFreezeExistingLaunchBeyondPauseBound() public {
        vm.prank(pauseGuardian);
        hook.setTvlCaps(0, 0);
        vm.warp(block.timestamp + 30 days);
        vm.roll(block.number + 1_000_000);
        _swap(key, alice, _buyDir(key, launchToken), -int256(1 ether), 0);
        (uint256 raised,) = hook.progressOf(poolId);
        assertGt(raised, 0, "existing launch frozen by the guardian past the 7-day pause bound");
    }

    // 1b: lowering poolCap under an EXISTING pool registered target strands it below graduation.
    function test_A1b_loweringPoolCapCannotStrandGraduation() public {
        _swap(key, alice, _buyDir(key, launchToken), -int256(4 ether), 0);
        uint256 g = hook.globalCap();
        vm.prank(pauseGuardian);
        hook.setTvlCaps(5 ether, g);
        try this.extSwap(key, bob, _buyDir(key, launchToken), -int256(12 ether)) {} catch {}
        assertEq(
            uint256(hook.phaseOf(poolId)),
            uint256(ILaunchHook.Phase.Graduated),
            "pool cannot reach its registered target: guardian stranded it in Bonding"
        );
    }

    // 1c: withdrawals never blocked by the cap lever or the pause (chair item 4).
    function test_A1c_capsAtZeroNeverBlockSellsOrSweeps() public {
        _swap(key, alice, _buyDir(key, launchToken), -int256(4 ether), 0);
        vm.prank(pauseGuardian);
        hook.setTvlCaps(0, 0);
        vm.prank(pauseGuardian);
        hook.pauseNewLaunches(7 days);
        uint256 bal = LaunchToken(launchToken).balanceOf(alice);
        _swap(key, alice, !_buyDir(key, launchToken), -int256(bal), 0);
        assertEq(LaunchToken(launchToken).balanceOf(alice), 0, "sell blocked");
        assertEq(hook.escrowedByQuote(address(quote)), 0, "escrow ledger not zero after full exit");
        hook.setBuybackVault(address(0xBB7));
        hook.sweepBuyback(poolId);
        hook.setCrewKey(poolId, address(0xC3E7));
        vm.prank(address(0xC3E7));
        hook.sweepCrew(poolId, address(0xC3E7));
        hook.sweepTreasury(poolId);
        vm.prank(creator);
        hook.claimCreatorFee(poolId);
    }

    // ATTACK 2: graduated rate is 1.00 percent on every path. Measure fee over quote moved.
    function test_A2_exactOutputBuyPaysFullRate() public {
        _graduate();
        uint256 b0 = _booked(poolId);
        uint256 q0 = quote.balanceOf(alice);
        _swap(key, alice, _buyDir(key, launchToken), int256(100 ether), 0);
        uint256 f = _booked(poolId) - b0;
        uint256 paid = q0 - quote.balanceOf(alice);
        emit log_named_uint("exact-out buy fee", f);
        emit log_named_uint("exact-out buy total quote paid", paid);
        emit log_named_uint("exact-out buy rate, 1e6 is 1.00pct", (f * 1e8) / paid);
        assertGe(f * 10_000, paid * 100 - 10_000, "exact-output buy pays under 1.00pct of what the swapper paid");
    }

    function test_A2b_exactOutputSellPaysFullRate() public {
        _graduate();
        uint256 b0 = _booked(poolId);
        uint256 q0 = quote.balanceOf(bob);
        _swap(key, bob, !_buyDir(key, launchToken), int256(1 ether), 0);
        uint256 f = _booked(poolId) - b0;
        uint256 received = quote.balanceOf(bob) - q0;
        uint256 gross = received + f;
        emit log_named_uint("exact-out sell rate on gross, 1e6 is 1.00pct", (f * 1e8) / gross);
        assertGe(f * 10_000, gross * 100 - 10_000, "exact-output sell pays under 1.00pct of gross quote out");
    }

    function test_A2c_dustSwapEvadesFee() public {
        _graduate();
        uint256 b0 = _booked(poolId);
        uint256 q0 = quote.balanceOf(alice);
        _swap(key, alice, _buyDir(key, launchToken), int256(1000), 0);
        uint256 paid = q0 - quote.balanceOf(alice);
        emit log_named_uint("dust exact-out buy quote paid", paid);
        emit log_named_uint("dust exact-out buy fee", _booked(poolId) - b0);
        assertGt(_booked(poolId) - b0, 0, "a nonzero graduated trade paid zero fee");
    }

    // ATTACK 3: the clone path. initialize() exists for Decision 1 (one hook clone per launch).
    function test_A3_clonePathCarriesCaps() public {
        uint160 mask = 16383;
        address clone = address((uint160(uint256(keccak256("seat2.clone"))) & ~mask) | PERMS);
        vm.etch(clone, abi.encodePacked(hex"363d3d373d3d3d363d73", address(hook), hex"5af43d82803e903d91602b57fd5bf3"));
        TokenFactory f2 = new TokenFactory(IPoolManager(address(manager)), ILaunchHook(clone), tokenImpl, 0, treasury);
        vm.prank(address(f2));
        LaunchHook(clone).initialize();
        emit log_named_uint("clone poolCap", LaunchHook(clone).poolCap());
        emit log_named_uint("clone globalCap", LaunchHook(clone).globalCap());
        emit log_named_address("clone pauseGuardian, immutable", LaunchHook(clone).pauseGuardian());
        try f2.launch(Currency.wrap(address(quote)), "C", "C", _p()) returns (address, PoolId id) {
            (, uint256 target) = LaunchHook(clone).progressOf(id);
            emit log_named_uint("clone launch registered target", target);
        } catch (bytes memory err) {
            emit log_named_bytes("clone launch reverted", err);
        }
        assertGt(LaunchHook(clone).poolCap(), 0, "clone hook has poolCap 0: the clone path is bricked");
    }

    // ATTACK 4: reentrancy on the new sweep path, NATIVE quote so the payout runs receive().
    function test_A4_crewSweepReentrancyNative() public {
        (address tok, PoolId id) = factory.launch(Currency.wrap(address(0)), "N", "N", _p());
        PoolKey memory k = PoolKey({
            currency0: Currency.wrap(address(0)),
            currency1: Currency.wrap(tok),
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });
        _swap(k, alice, true, -int256(4 ether), 4 ether);
        uint256 owed = hook.claimableCrew(id);
        assertGt(owed, 0, "setup: nothing accrued");
        ReenteringCrew rc = new ReenteringCrew(LaunchHook(address(hook)));
        rc.arm(id);
        hook.setCrewKey(id, address(rc));
        uint256 before = address(rc).balance;
        rc.sweep();
        assertTrue(rc.reentryAttempted(), "receive never ran: test proves nothing");
        assertFalse(rc.reentrySucceeded(), "reentrant sweep succeeded");
        assertEq(address(rc).balance - before, owed, "crew paid other than exactly once");
        assertEq(hook.claimableCrew(id), 0);
    }

    // ATTACK 5: escrow ledger desync across two pools under fuzzed buys and sells.
    function testFuzz_A5_escrowLedgerMatchesRaised(uint256 a1, uint256 a2, uint256 s1, uint256 s2) public {
        (address tok, PoolId id) = factory.launch(Currency.wrap(address(quote)), "B", "B", _p());
        PoolKey memory k = _keyFor(address(quote), tok);
        vm.prank(alice);
        LaunchToken(tok).approve(address(swapRouter), type(uint256).max);
        a1 = bound(a1, 1e9, 9 ether);
        a2 = bound(a2, 1e9, 9 ether);
        _swap(key, alice, _buyDir(key, launchToken), -int256(a1), 0);
        _swap(k, alice, _buyDir(k, tok), -int256(a2), 0);
        s1 = bound(s1, 0, LaunchToken(launchToken).balanceOf(alice));
        s2 = bound(s2, 0, LaunchToken(tok).balanceOf(alice));
        if (s1 > 0) _swap(key, alice, !_buyDir(key, launchToken), -int256(s1), 0);
        if (s2 > 0) _swap(k, alice, !_buyDir(k, tok), -int256(s2), 0);
        (uint256 r1,) = hook.progressOf(poolId);
        (uint256 r2,) = hook.progressOf(id);
        assertEq(hook.escrowedByQuote(address(quote)), r1 + r2, "escrow ledger desynced from quoteRaised");
    }

    // ATTACK 6: caps are raw units with one value for every quote. TokenFactory names USDC (6 dp) as a
    // quote. Property: the per-pool cap binds a USDC launch at all.
    // Round 4, F7 option B: A6 is an EXPECTED REFUSAL. Unclamped, ten billion USDC over 650,000
    // sellable tokens gives slope = 18 * 1e16 * 1e36 / (10 * 6.5e23^2) = 4.26e4, nonzero, so the launch
    // would register. It is refused by name only because the per-pool cap clamped the target to
    // 100,000 USDC, below the about 234,723 USDC floor for that supply. The refusal is the proof the
    // cap bound. The cap clamping a USDC target that the curve CAN price is test_F3_* (1,000 supply).
    function test_A6_poolCapBindsSixDecimalQuote() public {
        MockERC20 usdc = new MockERC20("USD", "USD", 6);
        ILaunchHook.LaunchParams memory p = _p();
        p.graduationTarget = uint96(10_000_000_000 * 1e6); // ten billion USDC
        vm.expectRevert(LaunchHookErrors.CurveSlopeRoundsToZero.selector);
        factory.launch(Currency.wrap(address(usdc)), "U", "U", p);
    }
}
