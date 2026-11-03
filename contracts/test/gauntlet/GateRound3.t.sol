// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

// Gate round 3 (protocol-designer, 2026-11-02). One block per seat-2 finding. The seat-2 file
// (Seat2Adversarial.t.sol) is the fail-before record for F1, F2, F3 and F6 (7 of its 10 tests failed
// at fb2c065). test_F4_sweepCannotBeRedirectedInsideDelay uses only the pre-round-3 API so it was
// also run, and failed, against fb2c065. The rest pin the new behaviour from both ends.

import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {PoolSwapTest} from "v4-core/test/PoolSwapTest.sol";
import {SwapParams} from "v4-core/types/PoolOperation.sol";
import {StateLibrary} from "v4-core/libraries/StateLibrary.sol";
import {CustomRevert} from "v4-core/libraries/CustomRevert.sol";
import {Hooks} from "v4-core/libraries/Hooks.sol";

import {LaunchPoolBase} from "../invariant/LaunchPoolBase.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {LaunchToken} from "../../src/token/LaunchToken.sol";
import {TokenFactory} from "../../src/token/TokenFactory.sol";
import {LaunchHook} from "../../src/LaunchHook.sol";
import {ILaunchHook} from "../../src/interfaces/ILaunchHook.sol";
import {MockHookToken} from "../mocks/MockHookToken.sol";
import {LaunchHookErrors} from "../../src/interfaces/Errors.sol";

/// @dev A quote with no decimals() at all.
contract NoDecimalsToken {
    function balanceOf(address) external pure returns (uint256) {
        return 0;
    }
}

contract GateRound3Test is LaunchPoolBase {
    using PoolIdLibrary for PoolKey;

    address internal bob = address(0xB0B);
    address internal vault1 = address(0xFA11);
    address internal vault2 = address(0xFA22);

    function setUp() public override {
        super.setUp();
        _fund(alice, quote);
        _fund(bob, quote);
    }

    function _fund(address a, MockERC20 q) internal {
        q.mint(a, 1e30);
        vm.startPrank(a);
        q.approve(address(swapRouter), type(uint256).max);
        LaunchToken(launchToken).approve(address(swapRouter), type(uint256).max);
        vm.stopPrank();
    }

    function _swap(PoolKey memory k, address actor, bool zfo, int256 amt) internal {
        uint160 limit = zfo ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;
        vm.prank(actor);
        swapRouter.swap(
            k,
            SwapParams({zeroForOne: zfo, amountSpecified: amt, sqrtPriceLimitX96: limit}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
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

    function _p(uint96 target) internal view returns (ILaunchHook.LaunchParams memory p) {
        p.creator = creator;
        p.graduationTarget = target;
        p.curveSupply = uint128(CURVE_SUPPLY);
        p.tradeFeeBps = 200;
        p.perWalletCapBps = 10_000;
        p.bucketBps = [uint16(1500), 4500, 2500, 1500];
    }

    /// @dev A 6-decimal launch on a 1,000-token supply. At the 1,000,000-token supply the curve
    ///      cannot solve any USDC target under about 235,000 USDC (slope floors to zero, F7), so the
    ///      cap fix is proven here on the supply the curve can price.
    function _pq(uint96 target) internal view returns (ILaunchHook.LaunchParams memory p) {
        p = _p(target);
        p.curveSupply = uint128(1_000 ether);
    }

    function test_F7_measure_sixDecimalQuoteAtMillionSupplyCannotLaunchUnderCap() public {
        MockERC20 usdc = new MockERC20("USD", "USD", 6);
        vm.expectRevert(LaunchHookErrors.CurveSlopeRoundsToZero.selector);
        factory.launch(Currency.wrap(address(usdc)), "U", "U", _p(uint96(10_000_000_000 * 1e6)));
    }

    // ================================================================== F1 guardian cap lever
    function test_F1_loweredCapsNeverBlockExistingPoolEvenInsideWindow() public {
        vm.prank(pauseGuardian);
        hook.setTvlCaps(0, 0);
        // no warp: the existing pool trades and graduates while the lowered caps are in force
        _swap(key, alice, _buyDir(key, launchToken), -int256(4 ether));
        _swap(key, bob, _buyDir(key, launchToken), -int256(12 ether));
        assertEq(uint256(hook.phaseOf(poolId)), uint256(ILaunchHook.Phase.Graduated), "existing pool blocked");
    }

    function test_F1_loweredGlobalCapFlooredAtEscrow() public {
        _swap(key, alice, _buyDir(key, launchToken), -int256(4 ether));
        uint256 held = hook.escrowedTotal();
        assertGt(held, 0);
        vm.prank(pauseGuardian);
        hook.setTvlCaps(5 ether, 1);
        assertEq(hook.globalCap(), held, "global cap not floored at the escrow held");
        assertEq(hook.poolCap(), 5 ether);
    }

    function test_F1_loweredCapBindsNewLaunchesOnly() public {
        vm.prank(pauseGuardian);
        hook.setTvlCaps(5 ether, 8 ether);
        (address tok, PoolId id) = factory.launch(Currency.wrap(address(quote)), "N", "N", _p(uint96(TARGET)));
        (, uint256 target) = hook.progressOf(id);
        assertEq(target, 5 ether, "new launch not bounded by the lowered pool cap");
        // the new pool registered under the lowered global cap: a deposit past 8 ether is refused
        PoolKey memory k = _keyFor(address(quote), tok);
        vm.prank(alice);
        LaunchToken(tok).approve(address(swapRouter), type(uint256).max);
        _swap(key, alice, _buyDir(key, launchToken), -int256(4 ether)); // existing pool: 3.92 escrow
        vm.expectRevert(); // WrappedError(TvlCapExceeded) from inside beforeSwap
        this.extSwap(k, alice, _buyDir(k, tok), -int256(5 ether)); // 3.92 + 4.9 > 8
        // while the existing pool keeps buying past the lowered global cap
        _swap(key, alice, _buyDir(key, launchToken), -int256(5 ether));
        assertGt(hook.escrowedTotal(), 8 ether, "existing pool held to the lowered global cap");
    }

    function extSwap(PoolKey memory k, address actor, bool zfo, int256 amt) external {
        _swap(k, actor, zfo, amt);
    }

    function test_F1_loweredCapExpiresAfterPauseBound() public {
        vm.prank(pauseGuardian);
        hook.setTvlCaps(5 ether, 8 ether);
        assertEq(hook.capsExpiry(), block.timestamp + 7 days);
        vm.warp(block.timestamp + 7 days - 1);
        assertEq(hook.poolCap(), 5 ether, "lowered cap lifted early");
        vm.warp(block.timestamp + 1);
        assertEq(hook.poolCap(), hook.DEFAULT_POOL_CAP(), "lowered pool cap outlived 7 days");
        assertEq(hook.globalCap(), hook.DEFAULT_GLOBAL_CAP(), "lowered global cap outlived 7 days");
        (, PoolId id) = factory.launch(Currency.wrap(address(quote)), "E", "E", _p(uint96(TARGET)));
        (, uint256 target) = hook.progressOf(id);
        assertEq(target, TARGET, "expired cap still binds a new launch");
    }

    function test_F1_raisedCapPersistsPastWindow() public {
        uint256 maxPool = hook.MAX_POOL_CAP();
        uint256 maxGlobal = hook.MAX_GLOBAL_CAP();
        vm.prank(pauseGuardian);
        hook.setTvlCaps(maxPool, maxGlobal);
        vm.warp(block.timestamp + 30 days);
        assertEq(hook.poolCap(), maxPool);
        assertEq(hook.globalCap(), maxGlobal);
    }

    // ================================================================== F2 clone path
    function test_F2_cloneLaunchesAndTrades() public {
        uint160 mask = 16383;
        address clone = address((uint160(uint256(keccak256("round3.clone"))) & ~mask) | PERMS);
        vm.etch(clone, abi.encodePacked(hex"363d3d373d3d3d363d73", address(hook), hex"5af43d82803e903d91602b57fd5bf3"));
        TokenFactory f2 = new TokenFactory(IPoolManager(address(manager)), ILaunchHook(clone), tokenImpl, 0, treasury);
        vm.prank(address(f2));
        LaunchHook(clone).initialize();
        assertEq(LaunchHook(clone).poolCap(), hook.DEFAULT_POOL_CAP(), "clone pool cap");
        assertEq(LaunchHook(clone).globalCap(), hook.DEFAULT_GLOBAL_CAP(), "clone global cap");
        (address tok, PoolId id) = f2.launch(Currency.wrap(address(quote)), "C", "C", _p(uint96(TARGET)));
        (, uint256 target) = LaunchHook(clone).progressOf(id);
        assertEq(target, TARGET, "clone launch target");
        PoolKey memory k = _keyFor(address(quote), tok);
        k.hooks = IHooks(clone);
        _swap(k, alice, _buyDir(k, tok), -int256(2 ether));
        (uint256 raised,) = LaunchHook(clone).progressOf(id);
        assertGt(raised, 0, "clone pool did not trade");
        assertEq(LaunchHook(clone).escrowedTotal(), raised, "clone escrow ledger");
    }

    // ================================================================== F3 decimals
    function test_F3_sixDecimalTargetCappedInWholeUnits() public {
        MockERC20 usdc = new MockERC20("USD", "USD", 6);
        (, PoolId id) = factory.launch(Currency.wrap(address(usdc)), "U", "U", _pq(uint96(10_000_000_000 * 1e6)));
        (, uint256 target) = hook.progressOf(id);
        assertEq(target, hook.poolCap() / 1e12, "USDC target not capped at poolCap whole units");
        assertEq(target, 100_000 * 1e6);
    }

    function test_F3_sixDecimalEscrowNormalised() public {
        MockERC20 usdc = new MockERC20("USD", "USD", 6);
        (address tok, PoolId id) = factory.launch(Currency.wrap(address(usdc)), "U", "U", _pq(uint96(10_000 * 1e6)));
        PoolKey memory k = _keyFor(address(usdc), tok);
        _fund(alice, usdc);
        _swap(k, alice, _buyDir(k, tok), -int256(1_000 * 1e6));
        (uint256 raised,) = hook.progressOf(id);
        assertEq(hook.escrowedByQuote(address(usdc)), raised, "raw ledger");
        assertEq(hook.escrowedTotal(), raised * 1e12, "global ledger not normalised to 18 decimals");
        // a global cap of 500 whole units refuses a NEW USDC pool's deposit past 500 USDC
        uint256 dp = hook.DEFAULT_POOL_CAP(); // read before the prank: a call argument consumes it
        vm.prank(pauseGuardian);
        hook.setTvlCaps(dp, 1_000 ether);
        (address tok2,) = factory.launch(Currency.wrap(address(usdc)), "V", "V", _pq(uint96(10_000 * 1e6)));
        PoolKey memory k2 = _keyFor(address(usdc), tok2);
        vm.expectRevert();
        this.extSwap(k2, alice, _buyDir(k2, tok2), -int256(600 * 1e6)); // ~980 + ~588 whole units > 1000
        _swap(k2, alice, _buyDir(k2, tok2), -int256(10 * 1e6));
    }

    function test_F3_unsupportedQuoteDecimalsRefused() public {
        MockERC20 wide = new MockERC20("W", "W", 24);
        vm.expectRevert();
        factory.launch(Currency.wrap(address(wide)), "W", "W", _p(uint96(TARGET)));
        NoDecimalsToken nd = new NoDecimalsToken();
        vm.expectRevert();
        factory.launch(Currency.wrap(address(nd)), "X", "X", _p(uint96(TARGET)));
    }

    // ================================================================== F4 buyback vault timelock
    // Pre-round-3 API only, so the same test ran against fb2c065 and FAILED there (redirected).
    function test_F4_sweepCannotBeRedirectedInsideDelay() public {
        _swap(key, alice, _buyDir(key, launchToken), -int256(4 ether));
        hook.setBuybackVault(vault1);
        // round 5 (S3-3): buyback accrued first, so the first set queues behind the 48-hour delay
        vm.warp(block.timestamp + 48 hours);
        hook.executeBuybackVaultChange();
        hook.setBuybackVault(vault2); // the redirect attempt
        uint256 owed = hook.claimableBuyback(poolId);
        hook.sweepBuyback(poolId);
        assertEq(quote.balanceOf(vault2), 0, "sweep redirected to the new vault with no delay");
        assertEq(quote.balanceOf(vault1), owed, "sweep did not pay the standing vault");
        assertEq(hook.buybackVault(), vault1);
    }

    function test_F4_changeTakesEffectOnlyAfter48h() public {
        hook.setBuybackVault(vault1);
        hook.setBuybackVault(vault2);
        assertEq(hook.pendingBuybackVault(), vault2);
        assertEq(hook.pendingBuybackVaultEta(), block.timestamp + 48 hours);
        vm.warp(block.timestamp + 48 hours - 1);
        vm.expectRevert(LaunchHookErrors.VaultChangeNotReady.selector);
        hook.executeBuybackVaultChange();
        _swap(key, alice, _buyDir(key, launchToken), -int256(4 ether));
        uint256 owed = hook.claimableBuyback(poolId);
        hook.sweepBuyback(poolId);
        assertEq(quote.balanceOf(vault1), owed, "inside the delay the sweep must pay the standing vault");
        vm.warp(block.timestamp + 1);
        vm.prank(alice); // anyone may apply a matured change
        hook.executeBuybackVaultChange();
        assertEq(hook.buybackVault(), vault2);
        assertEq(hook.pendingBuybackVault(), address(0));
        _swap(key, alice, _buyDir(key, launchToken), -int256(1 ether));
        uint256 owed2 = hook.claimableBuyback(poolId);
        hook.sweepBuyback(poolId);
        assertEq(quote.balanceOf(vault2), owed2);
    }

    function test_F4_ownerCancelsAndOnlyOwnerQueues() public {
        hook.setBuybackVault(vault1);
        vm.prank(alice);
        vm.expectRevert(LaunchHookErrors.NotAuthorizedToUnpause.selector);
        hook.setBuybackVault(alice);
        hook.setBuybackVault(vault2);
        vm.prank(alice);
        vm.expectRevert(LaunchHookErrors.NotAuthorizedToUnpause.selector);
        hook.cancelBuybackVaultChange();
        hook.cancelBuybackVaultChange();
        vm.warp(block.timestamp + 30 days);
        vm.expectRevert(LaunchHookErrors.NoPendingVault.selector);
        hook.executeBuybackVaultChange();
        assertEq(hook.buybackVault(), vault1);
    }

    function test_F4_requeueRestartsTheClock() public {
        hook.setBuybackVault(vault1);
        hook.setBuybackVault(vault2);
        vm.warp(block.timestamp + 47 hours);
        hook.setBuybackVault(address(0xFA33)); // re-queue: a fresh 48 hours
        vm.warp(block.timestamp + 2 hours);
        vm.expectRevert(LaunchHookErrors.VaultChangeNotReady.selector);
        hook.executeBuybackVaultChange();
    }

    // ================================================================== F6 exact-output rate
    function _exactOutBuy(uint256 tokensOut) internal returns (uint256 fee, uint256 paid) {
        uint256 b0 = _booked(poolId);
        uint256 q0 = quote.balanceOf(alice);
        _swap(key, alice, _buyDir(key, launchToken), int256(tokensOut));
        fee = _booked(poolId) - b0;
        paid = q0 - quote.balanceOf(alice);
    }

    function _exactOutSell(uint256 quoteOut) internal returns (uint256 fee, uint256 gross) {
        uint256 b0 = _booked(poolId);
        uint256 q0 = quote.balanceOf(bob);
        _swap(key, bob, !_buyDir(key, launchToken), int256(quoteOut));
        fee = _booked(poolId) - b0;
        uint256 received = quote.balanceOf(bob) - q0;
        assertEq(received, quoteOut, "exact-output sell did not deliver the specified amount");
        gross = received + fee;
    }

    function _assertOnePercent(uint256 fee, uint256 gross, string memory what) internal pure {
        // fee is exactly 1.00% of gross, rounded up by under one wei of fee: 100f in [gross, gross + 99)
        require(fee * 100 >= gross, string.concat(what, ": under 1.00 percent"));
        require(fee * 100 < gross + 99, string.concat(what, ": over 1.00 percent by a wei or more"));
    }

    function test_F6_exactOutputBuyIsOnePercentAtSeveralAmounts() public {
        _graduate();
        uint256[6] memory amts = [uint256(1), 1_000, 1e12, 1 ether, 37 ether, 5_000 ether];
        for (uint256 i = 0; i < amts.length; ++i) {
            (uint256 fee, uint256 paid) = _exactOutBuy(amts[i]);
            assertGt(fee, 0, "nonzero exact-output buy paid zero");
            assertEq(fee, (paid - fee + 98) / 99, "fee is not ceil(ammIn / 99)");
            _assertOnePercent(fee, paid, "exact-output buy");
        }
    }

    function test_F6_exactOutputSellIsOnePercentAtSeveralAmounts() public {
        _graduate();
        uint256[6] memory amts = [uint256(1), 1_000, 1e12, 0.01 ether, 0.3 ether, 1 ether];
        for (uint256 i = 0; i < amts.length; ++i) {
            (uint256 fee, uint256 gross) = _exactOutSell(amts[i]);
            assertEq(fee, (amts[i] + 98) / 99, "fee is not ceil(out / 99)");
            _assertOnePercent(fee, gross, "exact-output sell");
        }
    }

    function testFuzz_F6_exactOutputBothSides(uint256 tokensOut, uint256 quoteOut) public {
        _graduate();
        tokensOut = bound(tokensOut, 1, 10_000 ether);
        quoteOut = bound(quoteOut, 1, 1 ether);
        (uint256 f1, uint256 paid) = _exactOutBuy(tokensOut);
        _assertOnePercent(f1, paid, "fuzz exact-output buy");
        (uint256 f2, uint256 gross) = _exactOutSell(quoteOut);
        _assertOnePercent(f2, gross, "fuzz exact-output sell");
    }

    function test_F6_exactInputPathsUnchanged() public {
        _graduate();
        uint256 b0 = _booked(poolId);
        _swap(key, alice, _buyDir(key, launchToken), -int256(10 ether));
        assertEq(_booked(poolId) - b0, 0.1 ether, "exact-input buy fee moved");
    }

    // ================================================================== round 4: partial fill
    /// @dev Round 4 (MoneyPaths counterexample: fee 29,785 on a gross of 29,788). A before-side fee is
    ///      sized on the specified amount, so a graduated exact-input buy that stops at its price
    ///      limit must refuse, or the fee exceeds 1.00% of the quote that moved.
    function test_R4_graduatedPartialFillRefused() public {
        _graduate();
        bool zfo = _buyDir(key, launchToken);
        (uint160 p0,,,) = StateLibrary.getSlot0(manager, poolId);
        uint160 limit = zfo ? p0 - 1 : p0 + 1; // one unit of price: 1 ether cannot fill inside it
        vm.expectRevert(
            abi.encodeWithSelector(
                CustomRevert.WrappedError.selector,
                address(hook),
                IHooks.afterSwap.selector,
                abi.encodeWithSelector(LaunchHookErrors.GraduatedPartialFill.selector),
                abi.encodeWithSelector(Hooks.HookCallFailed.selector)
            )
        );
        vm.prank(bob);
        swapRouter.swap(
            key,
            SwapParams({zeroForOne: zfo, amountSpecified: -int256(1 ether), sqrtPriceLimitX96: limit}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    function test_R4_graduatedFullFillPaysExactlyOnePercent() public {
        _graduate();
        uint256 f0 = _booked(poolId);
        _swap(key, bob, _buyDir(key, launchToken), -int256(1 ether));
        assertEq(_booked(poolId) - f0, 0.01 ether, "a filled graduated buy pays 1.00% of the specified quote");
    }

    // ============================================ verifier A: owner footgun (setHookToken one-shot)
    function test_VA_setHookToken_deadAddressRevertsInvalidHookToken() public {
        vm.expectRevert(LaunchHookErrors.InvalidHookToken.selector);
        hook.setHookToken(address(0xB0B0)); // no code
        vm.expectRevert(LaunchHookErrors.InvalidHookToken.selector);
        hook.setHookToken(address(quote)); // has code, no isActive(): not an IHookToken
        assertEq(address(hook.hookToken()), address(0), "a refused token must leave the slot unset");
        // the slot is still open, so launches still work and a real impl can still be wired
        factory.launch(Currency.wrap(address(quote)), "V", "V", _p(uint96(TARGET)));
    }

    function test_VA_setHookToken_realImplSucceedsOnceThenReverts() public {
        MockHookToken real = new MockHookToken();
        hook.setHookToken(address(real));
        assertEq(address(hook.hookToken()), address(real));
        address second = address(new MockHookToken());
        vm.expectRevert(LaunchHookErrors.AlreadyInitialized.selector);
        hook.setHookToken(second);
        factory.launch(Currency.wrap(address(quote)), "V2", "V2", _p(uint96(TARGET)));
    }

    // Verifier A CANNOT DETERMINE closed: guardian setTvlCaps(1,1) on a live pool. Behaviour: it
    // never blocks or caps trades on an existing pool; global cap is floored at escrow held; the
    // pool cap of 1 wei makes every NEW launch revert CurveSlopeRoundsToZero.
    function test_VA_guardianSetTvlCaps_1_1_existingPoolKeepsTrading_newLaunchRefused() public {
        _swap(key, alice, _buyDir(key, launchToken), -int256(4 ether));
        uint256 held = hook.escrowedTotal();
        vm.prank(pauseGuardian);
        hook.setTvlCaps(1, 1);
        assertEq(hook.globalCap(), held, "global cap not floored at escrow held");
        assertEq(hook.poolCap(), 1);
        _swap(key, bob, _buyDir(key, launchToken), -int256(12 ether)); // existing pool still buys and graduates
        assertEq(uint256(hook.phaseOf(poolId)), uint256(ILaunchHook.Phase.Graduated), "existing pool blocked");
        _swap(key, alice, !_buyDir(key, launchToken), -int256(LaunchToken(launchToken).balanceOf(alice) / 2));
        // a new launch is refused: its target is bounded to 1 wei, so the curve slope rounds to zero
        vm.expectRevert(LaunchHookErrors.CurveSlopeRoundsToZero.selector);
        factory.launch(Currency.wrap(address(quote)), "N1", "N1", _p(uint96(TARGET)));
    }
}
