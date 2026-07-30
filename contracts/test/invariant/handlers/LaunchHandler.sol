// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {CommonBase} from "forge-std/Base.sol";
import {StdCheats} from "forge-std/StdCheats.sol";
import {StdUtils} from "forge-std/StdUtils.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId} from "v4-core/types/PoolId.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {PoolSwapTest} from "v4-core/test/PoolSwapTest.sol";
import {SwapParams} from "v4-core/types/PoolOperation.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {StateLibrary} from "v4-core/libraries/StateLibrary.sol";
import {CustomRevert} from "v4-core/libraries/CustomRevert.sol";
import {LaunchToken} from "../../../src/token/LaunchToken.sol";
import {ILaunchHook} from "../../../src/interfaces/ILaunchHook.sol";
import {LaunchHookErrors} from "../../../src/interfaces/Errors.sol";
import {LaunchHookHarness} from "../../mocks/LaunchHookHarness.sol";

/// @title LaunchHandler
/// @notice Drives random buys, sells and graduation-crossing buys against a LIVE launch pool through
///         the stock v4 PoolSwapTest router, and maintains the ghost accounting the conservation
///         invariants read. The ghosts are measured from ACTOR BALANCE DELTAS (what the world
///         actually paid and received), never from the hook's own accounting, so the invariants
///         compare two independent sources rather than restating contract state to itself.
contract LaunchHandler is CommonBase, StdCheats, StdUtils {
    using StateLibrary for IPoolManager;

    LaunchHookHarness public immutable hook;
    IPoolManager public immutable manager;
    PoolSwapTest public immutable swapRouter;
    MockERC20 public immutable quote;
    LaunchToken public immutable token;
    PoolKey internal key;
    PoolId public immutable pool;

    /// @dev true when spending the quote moves currency0 -> currency1.
    bool public immutable quoteIsCurrency0;

    address[] public actors;
    uint256 internal constant ACTOR_FUNDING = 10_000_000 ether;

    // --- ghost accounting, measured from actor balance deltas ---
    //
    // SCOPE, and why it is split. `ghost_quoteIn` / `ghost_quoteRefunded` are THE CURVE LOOP's
    // terms: quote paid into, and paid back out of, a swap that ARRIVED in the Bonding phase. That
    // is the flow invariant_01_curveConservation is written about. Once a pool is Graduated the
    // quote a seller receives comes out of the POL position on the AMM, not out of the curve escrow,
    // so folding it into the same ghost would compare two different conservation laws and the
    // curve-loop identity would break for a reason that is not a leak. Those flows are metered
    // separately below, and the GLOBAL, exact, phase-agnostic conservation law is asserted directly
    // against the PoolManager's balance in invariant_01b_quoteConservedExactly.
    uint256 public ghost_quoteIn; // curve loop: quote paid by buyers on a swap that began in Bonding
    uint256 public ghost_quoteRefunded; // curve loop: quote returned to sellers on a bonding sell
    uint256 public ghost_ammQuoteIn; // AMM leg: quote paid on a swap that began Graduated
    uint256 public ghost_ammQuoteOut; // AMM leg: quote received on a swap that began Graduated
    uint256 public ghost_feeSkimmed; // curve loop: fee booked (buckets + punitive POL) on a bonding swap
    uint256 public ghost_ammFeeSkimmed; // AMM leg: fee booked on a swap that began Graduated
    uint256 public ghost_supplyAtFlip; // launch-token totalSupply the instant the flip completed
    uint256 public ghost_graduations; // times the phase was observed to flip Bonding -> Graduated
    bool public ghost_graduated;

    // --- call counters, so a suite can see the shape of what actually ran ---
    uint256 public ghost_bondingBuys;
    uint256 public ghost_bondingSells;
    uint256 public ghost_graduatedBuys;
    uint256 public ghost_graduatedSells;
    uint256 public ghost_skipped; // preconditions unmet, no call made
    uint256 public ghost_reverts;

    // --- ratchets, tracked HERE and not in the suite, deliberately ---
    //
    // Foundry reverts the state changes an `invariant_*` function itself makes, so the high-water-mark
    // pattern written directly in a suite (`_seenMax = phase` at the end of the invariant) never
    // actually accumulates: every call reads a fresh zero. Measured 2026-07-18. The handler's storage
    // DOES persist across a run, so the ratchets live here and the suites assert the violation
    // counters are zero.
    uint8 public ghost_maxPhase; // highest phase ever observed
    uint256 public ghost_phaseRegressions; // times the phase went BACKWARDS (must stay 0)
    uint128 public ghost_polHigh; // highest post-graduation pool liquidity observed
    uint256 public ghost_polDrops; // times POL liquidity DECREASED after the flip (must stay 0)

    bytes4[] internal _revertSelectors; // deduped set of caught revert selectors

    constructor(
        LaunchHookHarness _hook,
        IPoolManager _manager,
        PoolSwapTest _swapRouter,
        PoolKey memory _key,
        MockERC20 _quote,
        address _token
    ) {
        hook = _hook;
        manager = _manager;
        swapRouter = _swapRouter;
        key = _key;
        quote = _quote;
        token = LaunchToken(_token);
        pool = PoolId.wrap(keccak256(abi.encode(_key)));
        quoteIsCurrency0 = Currency.unwrap(_key.currency0) == address(_quote);

        actors.push(address(0xA11CE));
        actors.push(address(0xB0B));
        actors.push(address(0xCA401));

        for (uint256 i = 0; i < actors.length; ++i) {
            address a = actors[i];
            _quote.mint(a, ACTOR_FUNDING);
            vm.startPrank(a);
            _quote.approve(address(_swapRouter), type(uint256).max);
            LaunchToken(_token).approve(address(_swapRouter), type(uint256).max);
            vm.stopPrank();
        }
    }

    function actorCount() external view returns (uint256) {
        return actors.length;
    }

    // ------------------------------------------------------------------------------------------
    // Actions
    // ------------------------------------------------------------------------------------------

    /// @notice A bonding buy (or, post-graduation, an ordinary AMM buy). Bounded so the fuzzer stays
    ///         in a range where crossing the 10 ether target is reachable within the run depth.
    function buy(uint256 actorSeed, uint256 amountSeed) external {
        address actor = _actor(actorSeed);
        uint256 amt = bound(amountSeed, 0.01 ether, 6 ether);
        _doSwap(actor, _buyDirection(), amt, true);
    }

    /// @notice A deliberately oversized buy, larger than the whole graduation target, so the fuzzer
    ///         reliably reaches the CROSSING swap rather than only ever inching towards it.
    function graduate(uint256 actorSeed) external {
        address actor = _actor(actorSeed);
        _doSwap(actor, _buyDirection(), 12 ether, true);
    }

    /// @notice A sell: tokens in -> quote out. Bounded to what the actor ACTUALLY HOLDS, so a sell
    ///         never reverts for the trivial reason of an insufficient balance and never exceeds the
    ///         curve cursor during bonding (supply is only ever held by actors or the hook).
    function sell(uint256 actorSeed, uint256 fractionSeed) external {
        address actor = _actor(actorSeed);
        uint256 bal = token.balanceOf(actor);
        if (bal == 0) {
            ghost_skipped++;
            return;
        }
        uint256 amt = bound(fractionSeed, 1, bal);
        _doSwap(actor, !_buyDirection(), amt, false);
    }

    // ------------------------------------------------------------------------------------------
    // The swap driver: measures the ghosts from real balance deltas, records any revert.
    // ------------------------------------------------------------------------------------------

    function _doSwap(address actor, bool zeroForOne, uint256 amountIn, bool isBuy) internal {
        bool wasBonding = hook.exposed_phase(pool) == ILaunchHook.Phase.Bonding;

        uint256 quoteBefore = quote.balanceOf(actor);
        uint256 feeBefore = _bookedFee();

        // Resolve the price limit BEFORE pranking: reading slot0 would consume the prank.
        uint160 limit = zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;

        vm.prank(actor);
        try swapRouter.swap(
            key,
            SwapParams({zeroForOne: zeroForOne, amountSpecified: -int256(amountIn), sqrtPriceLimitX96: limit}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        ) {
            uint256 quoteAfter = quote.balanceOf(actor);
            if (quoteAfter < quoteBefore) {
                if (wasBonding) ghost_quoteIn += quoteBefore - quoteAfter;
                else ghost_ammQuoteIn += quoteBefore - quoteAfter;
            } else {
                if (wasBonding) ghost_quoteRefunded += quoteAfter - quoteBefore;
                else ghost_ammQuoteOut += quoteAfter - quoteBefore;
            }
            // The fee term is scoped the same way the quote terms are, so the curve-loop identity
            // compares like with like. A fee booked on a swap that BEGAN Graduated is charged
            // against quote that landed in ghost_ammQuoteIn, and folding it into the curve-loop
            // ledger would make `out` grow while `in` did not.
            uint256 feeDelta = _bookedFee() - feeBefore;
            if (wasBonding) ghost_feeSkimmed += feeDelta;
            else ghost_ammFeeSkimmed += feeDelta;

            if (isBuy) {
                if (wasBonding) ghost_bondingBuys++;
                else ghost_graduatedBuys++;
            } else {
                if (wasBonding) ghost_bondingSells++;
                else ghost_graduatedSells++;
            }

            // Count the FLIP, not the state: only a call that arrived in Bonding and left in
            // Graduated is a graduation. This is what afterInvariant() gates the suite on.
            if (wasBonding && hook.exposed_phase(pool) == ILaunchHook.Phase.Graduated) {
                ghost_graduations++;
                ghost_graduated = true;
                // Snapshot the supply the flip left behind. Mint is renounced by the flip, so this
                // is the number the supply must equal forever after (invariant 2, graduated form).
                ghost_supplyAtFlip = token.totalSupply();
            }
            _ratchet();
        } catch (bytes memory reason) {
            ghost_reverts++;
            _recordRevert(reason);
        }
    }

    /// @dev The two ratchets the suites read: the phase must never go backwards, and once the pool
    ///      has graduated its POL liquidity must never decrease (there is no withdraw/sweep/rescue
    ///      path on LaunchHook and external removes are locked, so a drop is a rug path).
    function _ratchet() internal {
        uint8 ph = uint8(hook.exposed_phase(pool));
        if (ph < ghost_maxPhase) ghost_phaseRegressions++;
        if (ph > ghost_maxPhase) ghost_maxPhase = ph;

        if (ghost_graduated) {
            uint128 liq = manager.getLiquidity(pool);
            if (liq < ghost_polHigh) ghost_polDrops++;
            if (liq > ghost_polHigh) ghost_polHigh = liq;
        }
    }

    /// @dev The fee the hook has BOOKED for this pool, in wei: the four ACC_PRECISION-scaled buckets
    ///      de-scaled, plus the punitive anti-sniper accrual that routes to POL rather than to the
    ///      split. Both are quote-denominated and both come out of the quote a buyer paid, so
    ///      together they are the "skimmed" term of the conservation identity.
    function _bookedFee() internal view returns (uint256) {
        (uint256 bucketsWei, uint256 polWei) = hook.exposed_accrualTotals(pool);
        return bucketsWei + polWei;
    }

    function _buyDirection() internal view returns (bool) {
        return quoteIsCurrency0;
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[bound(seed, 0, actors.length - 1)];
    }

    // ------------------------------------------------------------------------------------------
    // Revert recording + the allowlist
    // ------------------------------------------------------------------------------------------

    /// @dev v4's PoolManager catches a reverting hook and re-reverts
    ///      CustomRevert.WrappedError(target, selector, reason, details). Record the hook's OWN inner
    ///      selector in that case, so the allowlist is expressed in LaunchHookErrors terms rather
    ///      than every hook revert collapsing to a single opaque WrappedError entry.
    function _recordRevert(bytes memory reason) internal {
        bytes4 sel = _selectorOf(reason);
        if (sel == CustomRevert.WrappedError.selector && reason.length > 4) {
            bytes memory payload = _slice4(reason);
            (,, bytes memory inner,) = abi.decode(payload, (address, bytes4, bytes, bytes));
            if (inner.length >= 4) sel = _selectorOf(inner);
        }
        for (uint256 i = 0; i < _revertSelectors.length; ++i) {
            if (_revertSelectors[i] == sel) return;
        }
        _revertSelectors.push(sel);
    }

    function _selectorOf(bytes memory data) internal pure returns (bytes4 sel) {
        if (data.length < 4) return bytes4(0);
        assembly {
            sel := mload(add(data, 0x20))
        }
    }

    function _slice4(bytes memory data) internal pure returns (bytes memory out) {
        out = new bytes(data.length - 4);
        for (uint256 i = 0; i < out.length; ++i) {
            out[i] = data[i + 4];
        }
    }

    function revertSelectorCount() external view returns (uint256) {
        return _revertSelectors.length;
    }

    function revertSelectorAt(uint256 i) external view returns (bytes4) {
        return _revertSelectors[i];
    }

    /// @notice THE DOCUMENTED ALLOWLIST of legitimately-expected reverts. EXACTLY ONE ENTRY.
    ///
    /// Everything else fails the run. Each entry must carry its justification here.
    ///
    /// --- LaunchHookErrors.InvalidCurveParams (0xaf276ab4) -------------------------------------
    ///
    /// FOURTH FINDING, 2026-07-18, and the only one of the four that is a CONTRACT behaviour rather
    /// than a stale test bound. Surfaced the first time the handler drove real sells; the old
    /// blanket `catch {}` would have hidden it completely.
    ///
    /// THE SOLE HOLDER CANNOT FULLY EXIT THE CURVE. Deterministic repro (two buys, then a sell of
    /// the entire balance, sole holder so balance == the curve cursor):
    ///
    ///     balance (== cursor)          493186375624357137748512
    ///     quoteRaised (escrow)              5940038671875000002
    ///     refundToSell(cursor -> 0)         5940038671875000003
    ///     SHORTFALL                                           1 wei
    ///
    ///     -> LaunchHook._bondingSwap sell branch, the M4 fail-closed guard
    ///        `if (grossRefund > L.quoteRaised) revert InvalidCurveParams();`
    ///        surfaced as WrappedError(hook, beforeSwap, 0xaf276ab4, HookCallFailed).
    ///
    /// The cause is the same per-swap truncation drift documented in CurveConservation's invariant 2
    /// note: each buy rounds the escrow down independently, so after N buys the curve integral
    /// evaluated over the whole cursor exceeds the escrow by O(N) wei, and unwinding the cursor to
    /// exactly zero asks for a wei the escrow does not hold. The guard is doing precisely its job
    /// (refusing to refund more quote than was escrowed is far better than the alternative), so this
    /// is a fail-closed guard with a UX edge, NOT a solvency bug: no value is lost and no other
    /// participant is affected.
    ///
    /// IMPACT, measured by bisection: the seller must leave dust behind. Selling `balance - 1`,
    /// `- 10` and `- 1_000` all still revert; `balance - 1_000_000` succeeds. So a full-exit
    /// transaction reverts and the holder must retry leaving ~1e6 wei (1e-12 of a token,
    /// economically nil) on the curve. Any UI or router offering a "sell 100%" button will revert
    /// for the last holder unless it shaves the amount.
    ///
    /// It is allowlisted rather than engineered around because it is genuine current behaviour that
    /// the suite SHOULD keep exercising. Reported to the operator; not fixed here (this task is
    /// test-side, and the fix is a judgement call in src/: clamp grossRefund to L.quoteRaised on a
    /// full unwind, or expose the exact maximum sellable amount as a view).
    function isAllowlistedRevert(bytes4 sel) external pure returns (bool) {
        return sel == LaunchHookErrors.InvalidCurveParams.selector;
    }
}
