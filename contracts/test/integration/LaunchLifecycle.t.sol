// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {Hooks} from "v4-core/libraries/Hooks.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {LPFeeLibrary} from "v4-core/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "v4-core/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {SwapParams} from "v4-core/types/PoolOperation.sol";
import {PoolSwapTest} from "v4-core/test/PoolSwapTest.sol";
import {HookMiner} from "v4-periphery/utils/HookMiner.sol";

import {LaunchHook} from "../../src/LaunchHook.sol";
import {LaunchToken} from "../../src/token/LaunchToken.sol";
import {TokenFactory} from "../../src/token/TokenFactory.sol";
import {ILaunchHook} from "../../src/interfaces/ILaunchHook.sol";
import {BondingCurve} from "../../src/curve/BondingCurve.sol";
import {LaunchHookErrors} from "../../src/interfaces/Errors.sol";

contract LaunchLifecycleTest is Test, Deployers {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;
    using BondingCurve for BondingCurve.Params;

    LaunchHook internal hook;
    TokenFactory internal factory;
    MockERC20 internal quote;

    address internal token;
    PoolKey internal launchKey;
    PoolId internal launchId;

    address internal treasury = address(0x7EA);
    address internal pauseGuardian = address(0x9A4D);
    address internal creator = address(0xC0FFEE);
    address internal alice = address(0xA11CE);

    uint256 internal constant TARGET = 10 ether;
    uint256 internal constant CURVE_SUPPLY = 1_000_000 ether;
    uint16 internal constant TRADE_FEE_BPS = 200; // 2.00%, the locked curve rate (ruling 2026-10-31)

    uint160 internal constant PERMS = uint160(
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG
            | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
            | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
    );

    function setUp() public {
        deployFreshManagerAndRouters();

        quote = new MockERC20("Quote", "Q", 18);
        address tokenImpl = address(new LaunchToken());

        bytes memory args = abi.encode(IPoolManager(address(manager)), treasury, pauseGuardian, address(this));
        (address hookAddr, bytes32 salt) = HookMiner.find(address(this), PERMS, type(LaunchHook).creationCode, args);
        hook = new LaunchHook{salt: salt}(IPoolManager(address(manager)), treasury, pauseGuardian, address(this));
        require(address(hook) == hookAddr, "hook address mismatch");

        factory = new TokenFactory(IPoolManager(address(manager)), ILaunchHook(address(hook)), tokenImpl, 0, treasury);
        hook.setFactory(address(factory));

        ILaunchHook.LaunchParams memory p;
        p.creator = creator;
        p.graduationTarget = uint96(TARGET);
        p.curveSupply = uint128(CURVE_SUPPLY);
        p.snipeWindow = 0; // the anti-sniper decay is covered by AntiSniperTest; keep this path plain
        p.tradeFeeBps = TRADE_FEE_BPS;
        p.snipeStartBps = 0; // ignored by the hook (derived from k, ruling item 5)
        p.perWalletCapBps = 10_000;
        p.creatorAllocationBps = 0;
        p.bucketBps = [uint16(1500), 4500, 2500, 1500]; // the locked split

        (token, launchId) = factory.launch(Currency.wrap(address(quote)), "Meme", "MEME", p);
        launchKey = _keyFor(address(quote), token);
        assertEq(PoolId.unwrap(launchKey.toId()), PoolId.unwrap(launchId), "key/id mismatch");

        // Fund the swapper and approve the router (the router is what calls transferFrom).
        quote.mint(alice, 1_000 ether);
        vm.startPrank(alice);
        quote.approve(address(swapRouter), type(uint256).max);
        LaunchToken(token).approve(address(swapRouter), type(uint256).max);
        vm.stopPrank();
    }

    // ------------------------------------------------------------------------------------------
    // Helpers
    // ------------------------------------------------------------------------------------------

    function _keyFor(address a, address b) internal view returns (PoolKey memory k) {
        (Currency c0, Currency c1) = a < b ? (Currency.wrap(a), Currency.wrap(b)) : (Currency.wrap(b), Currency.wrap(a));
        k = PoolKey({
            currency0: c0,
            currency1: c1,
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });
    }

    /// @dev true when spending the quote moves currency0 -> currency1.
    function _quoteIsCurrency0() internal view returns (bool) {
        return Currency.unwrap(launchKey.currency0) == address(quote);
    }

    /// @dev A price limit one tick-unit past the pool's CURRENT price, in the swap's direction. Any
    ///      remainder v4 is left to price on the pool's own AMM (only the graduation-crossing
    ///      overflow, by construction) therefore terminates immediately instead of walking the whole
    ///      tick range. This is an ordinary router-supplied limit, exactly what a real router sets;
    ///      it does not skip, mock or soften any part of the hook's settlement.
    function _limit(bool zeroForOne) internal view returns (uint160) {
        // Round 4: a graduated swap is priced by the AMM, and a one-unit limit made it a near-zero
        // partial fill that still paid 1.00% of the specified input (now refused, GraduatedPartialFill).
        // Bonding swaps are priced by the curve and ignore the AMM limit, so they keep the tight one.
        if (hook.phaseOf(launchId) == ILaunchHook.Phase.Graduated) {
            return zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;
        }
        (uint160 sqrtPriceX96,,,) = manager.getSlot0(launchId);
        return zeroForOne ? sqrtPriceX96 - 1 : sqrtPriceX96 + 1;
    }

    function _swap(address who, bool zeroForOne, uint256 amountIn) internal {
        // Resolve the limit BEFORE pranking: it reads slot0, and a read would consume the prank.
        uint160 limit = _limit(zeroForOne);
        vm.prank(who);
        swapRouter.swap(
            launchKey,
            SwapParams({zeroForOne: zeroForOne, amountSpecified: -int256(amountIn), sqrtPriceLimitX96: limit}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    function _buy(address who, uint256 quoteIn) internal {
        _swap(who, _quoteIsCurrency0(), quoteIn);
    }

    function _sell(address who, uint256 tokensIn) internal {
        _swap(who, !_quoteIsCurrency0(), tokensIn);
    }

    function _hookQuoteClaims() internal view returns (uint256) {
        return manager.balanceOf(address(hook), uint256(uint160(address(quote))));
    }

    // ------------------------------------------------------------------------------------------
    // 1. The pool opens at the curve terminal price (invariant 5, by construction)
    // ------------------------------------------------------------------------------------------

    function test_poolInitializedAtCurveTerminalPrice() public view {
        (uint160 sqrtPriceX96,,,) = manager.getSlot0(launchId);
        assertGt(sqrtPriceX96, 0, "pool not initialized");
        assertEq(uint256(hook.phaseOf(launchId)), uint256(ILaunchHook.Phase.Bonding));
        assertEq(LaunchToken(token).totalSupply(), 0, "no pre-mint on a 0-bps allocation");
    }

    // ------------------------------------------------------------------------------------------
    // 2. A REAL bonding buy through PoolSwapTest: quote escrowed as claims, tokens delivered
    // ------------------------------------------------------------------------------------------

    function test_bondingBuy_settlesAndEscrowsQuote() public {
        uint256 aliceQuoteBefore = quote.balanceOf(alice);

        _buy(alice, 1 ether);

        // The swapper actually paid, and actually received curve-priced tokens.
        assertEq(aliceQuoteBefore - quote.balanceOf(alice), 1 ether, "swapper did not pay the full input");
        assertGt(LaunchToken(token).balanceOf(alice), 0, "swapper received no tokens");

        // The quote is ESCROWED IN THE HOOK as v4 ERC-6909 claims. This is the contract
        // _settlePOLDeltas' quote-side burn depends on, now actually established upstream.
        assertEq(_hookQuoteClaims(), 1 ether, "the whole input must be escrowed as hook claims");

        // Curve state moved, and the fee accrued into the buckets (1% of the gross input).
        (uint256 quoteRaised,) = hook.progressOf(launchId);
        assertGt(quoteRaised, 0, "curve escrow did not advance");
        assertGt(hook.claimableCreatorFee(launchId), 0, "no bonding fee accrued to the creator bucket");
        assertEq(uint256(hook.phaseOf(launchId)), uint256(ILaunchHook.Phase.Bonding));

        // The bonding swap is consumed IN FULL, so v4 never runs its own AMM and slot0 is untouched.
        assertEq(LaunchToken(token).totalSupply(), LaunchToken(token).balanceOf(alice), "supply is not all held");
    }

    // ------------------------------------------------------------------------------------------
    // 3. A REAL bonding sell: cursor unwinds, the seller is paid out of the escrow
    // ------------------------------------------------------------------------------------------

    function test_bondingSell_returnsQuoteAndReclaimsInventory() public {
        _buy(alice, 1 ether);
        uint256 tokens = LaunchToken(token).balanceOf(alice);
        (uint256 raisedBefore,) = hook.progressOf(launchId);
        uint256 quoteBefore = quote.balanceOf(alice);

        _sell(alice, tokens / 2);

        assertGt(quote.balanceOf(alice), quoteBefore, "seller was not paid");
        (uint256 raisedAfter,) = hook.progressOf(launchId);
        assertLt(raisedAfter, raisedBefore, "curve escrow did not unwind");

        // Sold-back inventory is held by the hook as token claims, NOT burned off the seller, and
        // supply == cursor + heldClaims still holds.
        uint256 heldTokenClaims = manager.balanceOf(address(hook), uint256(uint160(token)));
        assertEq(heldTokenClaims, tokens / 2, "sold-back inventory not reclaimed as claims");
        assertEq(
            LaunchToken(token).totalSupply(),
            LaunchToken(token).balanceOf(alice) + heldTokenClaims,
            "supply/cursor/claims identity broken"
        );
    }

    /// REGRESSION, found 2026-07-19 by the graduation-crossing invariant campaign and fixed the
    /// same day. The sole holder could not sell their WHOLE balance. Every swap floors its own
    /// integral, so the curve integral drifts a few wei above the escrow over a launch's life
    /// (~1 wei per curve op). On a full unwind `refundToSell` therefore asked for 1 wei more than
    /// `quoteRaised` held and the M4 fail-closed guard reverted, so a "sell max" button would fail
    /// for the last holder. Bisection: balance-1, -10, -1_000 all reverted; only -1_000_000 cleared.
    ///
    /// This is the exact reproducing sequence from that campaign. A full unwind now clamps the
    /// refund to the remaining escrow, which is the accounting truth once the cursor hits zero.
    function test_soleHolder_canSellEntireBalance_fullUnwindClampsToEscrow() public {
        _buy(alice, 1);
        _buy(alice, 39062500000000);

        uint256 balance = LaunchToken(token).balanceOf(alice);
        assertGt(balance, 0, "no position to unwind");
        (uint256 raisedBefore,) = hook.progressOf(launchId);
        uint256 quoteBefore = quote.balanceOf(alice);

        // Before the fix this reverted with InvalidCurveParams, wrapped by v4 as HookCallFailed.
        _sell(alice, balance);

        assertEq(LaunchToken(token).balanceOf(alice), 0, "holder still holds tokens after full exit");
        assertGt(quote.balanceOf(alice), quoteBefore, "seller was not paid on the full unwind");
        assertGt(raisedBefore, 0, "nothing was ever escrowed, the repro did not arm");

        // The escrow drains to exactly zero: no quote is stranded behind a cursor of zero.
        // progressOf returns (quoteRaised, graduationTarget), so the second value is the static
        // target and is deliberately not asserted on here.
        (uint256 raisedAfter,) = hook.progressOf(launchId);
        assertEq(raisedAfter, 0, "escrow left stranded with no tokens outstanding");

        // The cursor is zero, proven through the identity the rest of this suite maintains:
        // totalSupply == cursor + heldClaims. With the cursor at zero, every minted token is
        // sitting back on the hook as reclaimed inventory.
        assertEq(
            LaunchToken(token).totalSupply(),
            manager.balanceOf(address(hook), uint256(uint160(token))),
            "cursor did not return to zero: supply not fully reclaimed as hook claims"
        );
    }

    /// The clamp must NOT apply to a partial sell: there, escrow headroom has to remain for the
    /// holders still in, so an integral exceeding escrow stays a real fault and must still revert.
    function test_partialSell_stillLeavesEscrowForRemainingHolders() public {
        _buy(alice, 1 ether);
        uint256 balance = LaunchToken(token).balanceOf(alice);

        _sell(alice, balance / 2);

        (uint256 raisedAfter, uint256 soldAfter) = hook.progressOf(launchId);
        assertGt(soldAfter, 0, "cursor should not be zero after a partial sell");
        assertGt(raisedAfter, 0, "escrow must remain to back the tokens still outstanding");
    }

    /// The next buy must SPEND the reclaimed inventory before minting anything new (invariant 2).
    function test_buyAfterSell_spendsReclaimedInventoryBeforeMinting() public {
        _buy(alice, 1 ether);
        _sell(alice, LaunchToken(token).balanceOf(alice) / 2);
        uint256 supplyBefore = LaunchToken(token).totalSupply();
        uint256 claimsBefore = manager.balanceOf(address(hook), uint256(uint160(token)));
        assertGt(claimsBefore, 0);

        _buy(alice, 0.1 ether);

        uint256 claimsAfter = manager.balanceOf(address(hook), uint256(uint160(token)));
        assertLt(claimsAfter, claimsBefore, "reclaimed inventory was not spent");
        // Supply only grows by the shortfall, never by the full fill.
        assertLe(
            LaunchToken(token).totalSupply() - supplyBefore,
            LaunchToken(token).balanceOf(alice),
            "minted more than the shortfall"
        );
    }

    // ------------------------------------------------------------------------------------------
    // 4. THE ONE THAT MATTERS: a real graduating swap, end to end, on the same PoolId
    // ------------------------------------------------------------------------------------------

    function test_graduatingSwap_endToEnd_samePoolId() public {
        _buy(alice, 1 ether);
        assertEq(uint256(hook.phaseOf(launchId)), uint256(ILaunchHook.Phase.Bonding));

        PoolId idBefore = launchKey.toId();

        // A single buy larger than the remaining raise. It fills the curve to EXACTLY the target,
        // flips inside this same swap callback, and the overflow prices on the graduated pool.
        _buy(alice, 20 ether);

        // Graduated, on the SAME PoolId (graduate in place, no migration).
        assertEq(uint256(hook.phaseOf(launchId)), uint256(ILaunchHook.Phase.Graduated), "did not graduate");
        assertEq(PoolId.unwrap(launchKey.toId()), PoolId.unwrap(idBefore), "PoolId changed");

        // Mint is permanently renounced by the flip.
        assertTrue(LaunchToken(token).mintRenounced(), "mint not renounced at the flip");

        // The graduation threshold was actually crossed by escrowed quote, not by an admin call.
        // The curve fills to targetCursor, the largest cursor whose integral is <= target, so the
        // raise can land up to one wei under the target; that is the documented rounding tolerance,
        // not a shortfall.
        (uint256 quoteRaised, uint256 target) = hook.progressOf(launchId);
        assertGe(quoteRaised + 1, target, "target not reached");

        // The escrowed quote is GONE from the hook after the flip, because the POL seed consumed it.
        // What is left is the accrued fee buckets, which are not escrow. See
        // test_graduation_strandsNoQuote for the exact accounting.
        assertLt(_hookQuoteClaims(), quoteRaised / 10, "the raise was not seeded into POL");

        // The pool is initialized and live at a real price.
        (uint160 sqrtPriceX96,,,) = manager.getSlot0(launchId);
        assertGt(sqrtPriceX96, 0);
    }

    /// @notice THE INVERSION. This test used to be
    ///         `test_graduation_seedsZeroPOL_pendingCurveReserveDecision` and asserted the honest
    ///         negative result: the flip completed but seeded NO liquidity, because _deriveCurve
    ///         solved over the whole curveSupply so a launch that hit its target had sold every
    ///         token. The POL curve reserve (LaunchHook.POL_RESERVE_BPS = 3500, operator-signed
    ///         2026-07-18) closed that. It now asserts the positive: a graduated pool opens with
    ///         real, nonzero, TWO-SIDED protocol-owned liquidity.
    function test_graduation_seedsRealTwoSidedPOL() public {
        _buy(alice, 1 ether);
        _buy(alice, 20 ether);
        assertEq(uint256(hook.phaseOf(launchId)), uint256(ILaunchHook.Phase.Graduated));

        // 1. The pool has real liquidity. It is tradeable.
        assertGt(manager.getLiquidity(launchId), 0, "graduated pool has no POL");

        // 2. BOTH SIDES are actually present. The PoolManager custodies the quote and the launch
        //    token the position consumed; a one-sided add would leave one of these at zero. The
        //    hook's outstanding ERC-6909 claims (the accrued fee buckets) are also sitting in the
        //    manager's ERC20 balance, so they are netted out to isolate the position itself.
        uint256 poolQuote = quote.balanceOf(address(manager)) - _hookQuoteClaims();
        uint256 poolToken =
            LaunchToken(token).balanceOf(address(manager)) - manager.balanceOf(address(hook), uint256(uint160(token)));
        assertGt(poolQuote, 0, "no quote side in the pool");
        assertGt(poolToken, 0, "no token side in the pool");

        // 3. The token side came from the RESERVE, not from thin air: the reserve is 35% of the
        //    curve supply, and the position holds essentially all of it.
        uint256 reserve = (CURVE_SUPPLY * 3500) / 10_000;
        assertApproxEqRel(poolToken, reserve, 0.05e18, "the POL token side is not the curve reserve");

        // 4. The position consumed essentially ALL the escrowed quote (the raise), not a sliver.
        (uint256 quoteRaised,) = hook.progressOf(launchId);
        assertApproxEqRel(poolQuote, quoteRaised, 0.01e18, "POL did not consume the escrowed raise");
    }

    /// @notice The escrow is DRAINED by the flip, and no meaningful quote is stranded in the hook.
    ///
    /// This is the one-sided-error check behind the 35% choice. Below the balance point
    /// (R = (k+1)/(3k+1) = 34.48%) the token side binds the full-range add, the position cannot
    /// consume all the escrowed quote, and the leftover sits as hook-held ERC-6909 claims that NO
    /// function in LaunchHook can ever withdraw: permanently locked. So the leftover must be zero.
    ///
    /// The quote claims the hook legitimately still holds after the flip are the accrued FEE buckets
    /// (pull-claimable, not escrow). The bonding fee is tradeFeeBps of each GROSS input, taken before
    /// the curve fill, so that total is exactly computable from the two inputs this test made.
    function test_graduation_strandsNoQuote() public {
        _buy(alice, 1 ether);
        _buy(alice, 20 ether);
        assertEq(uint256(hook.phaseOf(launchId)), uint256(ILaunchHook.Phase.Graduated));

        uint256 feesCharged = ((1 ether + 20 ether) * uint256(TRADE_FEE_BPS)) / 10_000;
        uint256 held = _hookQuoteClaims();

        // Everything the hook still holds is fee, nothing is stranded escrow.
        assertLe(held, feesCharged, "the hook holds more quote than the fees it charged: quote stranded");

        uint256 stranded = held > feesCharged ? held - feesCharged : 0;
        assertEq(stranded, 0, "escrowed quote was stranded with no withdrawal path");
    }

    /// @notice THE OPERATOR'S HEADLINE CLAIM, proved end to end on a real pool: the reserve changed
    ///         how many TOKENS the raise buys, not how much QUOTE it takes to graduate.
    ///
    /// Graduation still fires at exactly `graduationTarget` quote raised (to the documented one-wei
    /// floor tolerance), which is the same number it fired at before the reserve landed. What changed
    /// is that the buyers now hold ~65% of curveSupply at that moment instead of 100%, and the other
    /// 35% is the POL the pool opens with.
    function test_graduationCostsTheSameQuote_reserveOnlyChangesTokensBought() public {
        _buy(alice, 1 ether);
        _buy(alice, 20 ether);
        assertEq(uint256(hook.phaseOf(launchId)), uint256(ILaunchHook.Phase.Graduated), "did not graduate");

        // The quote it took to graduate is the target, unchanged by the reserve.
        (uint256 quoteRaised, uint256 target) = hook.progressOf(launchId);
        assertEq(target, TARGET, "target moved");
        assertLe(quoteRaised, TARGET, "the curve raised MORE than the target");
        assertGe(quoteRaised + 1, TARGET, "the curve did not raise the target");

        // What the reserve changed: the tokens that quote bought. Alice holds ~65% of curveSupply,
        // not 100%. (The tiny excess over 65% is the graduation-overflow fill on the freshly seeded
        // AMM, which is a real trade at the AMM price, not curve inventory.)
        uint256 sellable = (CURVE_SUPPLY * 6500) / 10_000;
        assertApproxEqRel(
            LaunchToken(token).balanceOf(alice), sellable, 0.001e18, "buyers did not receive the sellable supply"
        );
        assertLt(LaunchToken(token).totalSupply(), CURVE_SUPPLY, "the curve minted the whole supply");
    }

    /// @notice CRITICAL: the pool must be initialized at the curve's marginal price at TARGETCURSOR,
    ///         not at curveSupply. Those were the same number before the reserve and are different
    ///         now. registerLaunch hands this price to TokenFactory and the POL seed lands at it, so
    ///         if it were evaluated at curveSupply the pool would open at the wrong price, invariant 5
    ///         (AMM opening price == curve terminal price) would silently break, and the flip would
    ///         create an arbitrage gap against its own POL.
    ///
    /// The test computes BOTH candidate prices and asserts slot0 matches the targetCursor one and is
    /// NOT the curveSupply one, so it discriminates between the two rather than just restating a
    /// formula.
    function test_poolInitPrice_isCurveMarginalPriceAtTargetCursor() public view {
        (uint160 sqrtPriceX96,,,) = manager.getSlot0(launchId);

        // Mirror _deriveCurve exactly. UPDATED 2026-07-20: basePrice was a fixed 10%
        // (TARGET*SCALE/(10*sellable)); the derivation now solves it as the exact remainder of the
        // floored slope, so this mirror must too or it drifts from the stored curve in the low digits.
        uint256 sellable = (CURVE_SUPPLY * 6500) / 10_000;
        uint256 targetScaled = uint256(TARGET) * BondingCurve.SCALE;
        uint256 slope = (2 * 9 * targetScaled) / (10 * sellable * sellable);
        uint256 basePrice = (targetScaled - (slope * sellable * sellable) / 2) / sellable;
        uint256 cursor = BondingCurve.Params(basePrice, slope).targetCursor(TARGET);

        uint160 atCursor = _encode(basePrice + slope * cursor);
        uint160 atCurveSupply = _encode(basePrice + slope * CURVE_SUPPLY);

        assertEq(sqrtPriceX96, atCursor, "pool did not open at the curve price at targetCursor");
        assertTrue(sqrtPriceX96 != atCurveSupply, "pool opened at the curveSupply price: invariant 5 broken");
    }

    /// @dev Mirror of LaunchHook._curveTerminalSqrtPriceX96 for the orientation this pool has.
    function _encode(uint256 ratioX36) internal view returns (uint160) {
        uint256 inner = (Currency.unwrap(launchKey.currency0) == token)
            ? (ratioX36 << 96) / BondingCurve.SCALE
            : (BondingCurve.SCALE << 96) / ratioX36;
        return uint160(BondingCurve.sqrt(inner << 96));
    }

    // ------------------------------------------------------------------------------------------
    // 5. The always-on splitter runs on a graduated swap (the fee-collection wiring)
    // ------------------------------------------------------------------------------------------

    function test_graduatedSwap_collectsFeeAndAccruesSplit() public {
        _buy(alice, 1 ether);
        _buy(alice, 20 ether);
        assertEq(uint256(hook.phaseOf(launchId)), uint256(ILaunchHook.Phase.Graduated));

        uint256 creatorBefore = hook.claimableCreatorFee(launchId);
        uint256 claimsBefore = _hookQuoteClaims();
        uint256 aliceBefore = quote.balanceOf(alice);

        _buy(alice, 1 ether); // a post-graduation trade

        // The hook COLLECTED the GRADUATED rate (1.00%, ruling 2026-10-31; the curve rate is 2.00%)
        // off the input (as claims) and the splitter accrued exactly that, creator share 45%.
        assertEq(hook.GRADUATED_FEE_BPS(), 100, "locked graduated rate is not 1.00%");
        uint256 collected = _hookQuoteClaims() - claimsBefore;
        assertEq(collected, (1 ether * uint256(hook.GRADUATED_FEE_BPS())) / 10_000, "graduated fee not collected");
        assertGt(hook.claimableCreatorFee(launchId), creatorBefore, "splitter did not accrue");
        assertApproxEqAbs(
            hook.claimableCreatorFee(launchId) - creatorBefore,
            (collected * hook.CREATOR_BPS()) / 10_000,
            1,
            "creator share of the graduated fee is not 45%"
        );

        // The swapper paid the hook fee PLUS whatever the AMM actually filled. Before the POL curve
        // reserve landed the pool had no liquidity, so the AMM filled nothing and this was exactly
        // the fee; now the pool is real, so the router's one-tick price limit lets a small fill
        // through. What must still hold is that the hook itself charged nothing beyond its fee.
        uint256 paid = aliceBefore - quote.balanceOf(alice);
        assertGe(paid, collected, "swapper paid less than the hook fee");
        // Round 4: a graduated exact-input buy fills in full or refuses (GraduatedPartialFill), so
        // the swapper pays exactly the specified input and the hook's cut is exactly 1.00% of it.
        assertEq(paid * 100, collected * 10_000, "the graduated fee is not exactly 1.00% of the quote paid");
        assertGt(LaunchToken(token).balanceOf(alice), 0, "the graduated pool did not trade");
    }

    // ------------------------------------------------------------------------------------------
    // 6. `_payout`: value ACTUALLY LEAVES the hook (authored 2026-07-19; was a placeholder)
    //
    // Before this, every bucket accrued correctly, every watermark advanced correctly, and no wei
    // could ever be withdrawn by anyone: `_payout` returned without moving anything, so a claim
    // burned the caller's entitlement and paid nothing. These tests assert the real ERC-20 balance
    // moves, which is the only thing that distinguishes a working claim from that placeholder.
    // ------------------------------------------------------------------------------------------

    /// @dev Drive a launch to Graduated with a post-graduation trade, so all four buckets carry a
    ///      real accrual backed by real hook-held claims.
    function _graduateAndAccrue() internal {
        _buy(alice, 1 ether);
        _buy(alice, 20 ether);
        _buy(alice, 1 ether);
        assertEq(uint256(hook.phaseOf(launchId)), uint256(ILaunchHook.Phase.Graduated));
    }

    function test_payout_creatorReceivesRealQuote() public {
        _graduateAndAccrue();

        uint256 owed = hook.claimableCreatorFee(launchId);
        assertGt(owed, 0, "nothing accrued to the creator: the test proves nothing");

        uint256 balBefore = quote.balanceOf(creator);
        uint256 claimsBefore = _hookQuoteClaims();

        vm.prank(creator);
        hook.claimCreatorFee(launchId);

        assertEq(quote.balanceOf(creator) - balBefore, owed, "creator did not receive the quote");
        // The payout burns exactly that many of the hook's ERC-6909 claims. This is the identity
        // that proves the money came out of the hook's own escrowed fee balance and not from
        // somewhere it should not have reached (the POL position, or another launch).
        assertEq(claimsBefore - _hookQuoteClaims(), owed, "claims burned must equal the amount paid");
        assertEq(hook.claimableCreatorFee(launchId), 0, "the watermark did not advance");
    }

    function test_payout_treasurySweepReceivesRealQuote() public {
        _graduateAndAccrue();

        uint256 balBefore = quote.balanceOf(treasury);
        uint256 claimsBefore = _hookQuoteClaims();

        // Permissionless trigger, immutable destination: alice sweeps, the treasury is paid.
        vm.prank(alice);
        hook.sweepTreasury(launchId);

        uint256 paid = quote.balanceOf(treasury) - balBefore;
        assertGt(paid, 0, "the treasury received nothing");
        assertEq(claimsBefore - _hookQuoteClaims(), paid, "claims burned must equal the amount paid");
    }

    /// @dev UPDATED 2026-11-02 (gate round 2) to the locked split. Bucket [2] is no longer an
    ///      activity-metered participant pool: under the node ruling of 2026-10-31 it is the token's
    ///      own CREW (25%), a single-beneficiary accrual swept only by the pool's registered crew key.
    ///      The designed change: no trader (neither alice nor the router the old meter saw) accrues a
    ///      participant reward, and the 25% sits in the crew escrow until the crew key sweeps it. The
    ///      payout property is unchanged: `_payout` moves real quote on this bucket's path, the view
    ///      equals the amount paid, and the claims burned equal the amount paid.
    function test_payout_participantReceivesRealQuote() public {
        _graduateAndAccrue();

        // No trader is a participant any more (designed change, not a loss of coverage).
        uint256 epoch = hook.currentEpoch(launchId);
        assertEq(hook.claimableRewards(launchId, address(swapRouter), epoch), 0, "router still metered");
        assertEq(hook.claimableRewards(launchId, alice, epoch), 0, "trader still metered");

        uint256 owed = hook.claimableCrew(launchId);
        assertGt(owed, 0, "nothing accrued to the crew escrow: the test proves nothing");
        assertTrue(hook.crewEscrowOf(launchId) != address(0), "no crew escrow identity");

        // Before a crew key is registered nobody can sweep.
        address crewKey = address(0xC4E3);
        vm.prank(alice);
        vm.expectRevert(LaunchHookErrors.NotCrewKey.selector);
        hook.sweepCrew(launchId, alice);
        hook.setCrewKey(launchId, crewKey); // first set: the protocol (deployOwner = this test)

        uint256 balBefore = quote.balanceOf(crewKey);
        uint256 claimsBefore = _hookQuoteClaims();
        vm.prank(crewKey);
        hook.sweepCrew(launchId, crewKey);

        // The view and the sweep share one definition, so the quoted amount is exactly payable.
        assertEq(quote.balanceOf(crewKey) - balBefore, owed, "the view quoted a balance the sweep could not pay");
        assertEq(claimsBefore - _hookQuoteClaims(), owed, "claims burned must equal the amount paid");
        assertEq(hook.claimableCrew(launchId), 0, "the crew watermark did not advance");
    }

    /// A claim pays ONCE. The second attempt reverts rather than paying twice or paying zero.
    function test_payout_secondClaimHasNothingLeft() public {
        _graduateAndAccrue();

        vm.prank(creator);
        hook.claimCreatorFee(launchId);

        vm.prank(creator);
        vm.expectRevert();
        hook.claimCreatorFee(launchId);
    }

    /// Only the beneficiary is paid. A stranger claiming the creator cut reverts and moves nothing.
    function test_payout_onlyBeneficiaryIsPaid() public {
        _graduateAndAccrue();

        uint256 claimsBefore = _hookQuoteClaims();
        vm.prank(alice);
        vm.expectRevert();
        hook.claimCreatorFee(launchId);
        assertEq(_hookQuoteClaims(), claimsBefore, "a failed claim must move nothing");
    }

    /// CONSERVATION, the property an auditor reading only `_payout` would want: draining every
    /// bucket cannot pay out more than the hook actually holds, and it cannot touch the POL the
    /// flip seeded. If the buckets ever over-ran the claims backing them, `take` reverts inside the
    /// unlock callback and the claim fails closed rather than half-paying.
    function test_payout_totalDrainNeverExceedsHeldClaims() public {
        _graduateAndAccrue();

        uint256 claimsBefore = _hookQuoteClaims();
        uint128 polBefore = manager.getLiquidity(launchId);
        assertGt(polBefore, 0, "no POL was seeded: the test proves nothing");

        uint256 paid;
        uint256 b;

        b = quote.balanceOf(creator);
        vm.prank(creator);
        hook.claimCreatorFee(launchId);
        paid += quote.balanceOf(creator) - b;

        // Bucket [2], the crew (locked split, 2026-11-02): swept by the registered crew key.
        address crewKey = address(0xC4E3);
        hook.setCrewKey(launchId, crewKey); // deployOwner = this test
        b = quote.balanceOf(crewKey);
        vm.prank(crewKey);
        hook.sweepCrew(launchId, crewKey);
        paid += quote.balanceOf(crewKey) - b;

        // Bucket [3], the UNTOLL buyback: swept to the protocol-set vault, anyone may trigger.
        address vault = address(0xB0B0);
        hook.setBuybackVault(vault);
        // round 5 (S3-3): buyback accrued first, so the first set queues behind the 48-hour delay
        vm.warp(block.timestamp + 48 hours);
        hook.executeBuybackVaultChange();
        b = quote.balanceOf(vault);
        vm.prank(alice);
        hook.sweepBuyback(launchId);
        paid += quote.balanceOf(vault) - b;

        b = quote.balanceOf(treasury);
        vm.prank(alice);
        hook.sweepTreasury(launchId);
        paid += quote.balanceOf(treasury) - b;

        assertGt(paid, 0, "nothing was withdrawable");
        assertEq(hook.claimableCreatorFee(launchId), 0, "creator bucket not drained");
        assertEq(hook.claimableCrew(launchId), 0, "crew bucket not drained");
        assertEq(hook.claimableBuyback(launchId), 0, "buyback bucket not drained");
        assertLe(paid, claimsBefore, "the hook paid out more than it held");
        assertEq(claimsBefore - _hookQuoteClaims(), paid, "claims burned must equal the total paid");
        // The POL position is not a bucket and no claim path can settle against it (inv. 6 / 24).
        assertEq(manager.getLiquidity(launchId), polBefore, "a claim reached the protocol-owned liquidity");
    }
}
