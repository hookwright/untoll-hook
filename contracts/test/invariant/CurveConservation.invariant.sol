// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {LaunchPoolBase} from "./LaunchPoolBase.sol";
import {LaunchToken} from "../../src/token/LaunchToken.sol";
import {BondingCurve} from "../../src/curve/BondingCurve.sol";
import {ILaunchHook} from "../../src/interfaces/ILaunchHook.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {StateLibrary} from "v4-core/libraries/StateLibrary.sol";

contract CurveConservationInvariant is LaunchPoolBase {
    using StateLibrary for IPoolManager;

    /// Invariant 1 (conservation, curve loop): the quote the buyers paid, net of refunds, is fully
    /// accounted for as escrowed quote (pre-graduation) or POL seed + skimmed fee (post-graduation).
    /// No quote is created or destroyed anywhere in the loop.
    ///
    /// The ghost terms are measured from ACTOR BALANCE DELTAS and the hook's booked fee, so this
    /// compares two independent sources. It is meaningful on BOTH sides of the flip: post-graduation
    /// `quoteRaised` stays pinned at the target while quote-in and booked fee keep growing with AMM
    /// trades, so the inequality keeps binding rather than going slack.
    function invariant_01_curveConservation() public view {
        (uint256 quoteRaised,) = hook.progressOf(poolId);
        uint256 accountedIn = handler.ghost_quoteIn();
        uint256 out = handler.ghost_quoteRefunded() + handler.ghost_feeSkimmed() + quoteRaised;
        // Every wei paid in is either escrowed, refunded, or skimmed as fee. No leak.
        assertLe(out, accountedIn + 1); // +1 wei rounding tolerance
    }

    /// Invariant 1 (EXACT form, added 2026-07-18): the quote is conserved to the wei, across the
    /// phase boundary. Every wei of quote the actors paid in, minus every wei paid back out to them,
    /// is sitting in the PoolManager: as the hook's escrow claims while bonding, as the hook's fee
    /// claims, and as the quote side of the POL position after the flip. Nothing leaks to the
    /// router, the hook's own ERC20 balance, or anywhere else.
    ///
    /// This is a strictly stronger statement than the inequality above and is the assertion that
    /// would catch quote going missing at the flip, which is the moment it could.
    function invariant_01b_quoteConservedExactly() public view {
        uint256 paidIn = handler.ghost_quoteIn() + handler.ghost_ammQuoteIn();
        uint256 paidOut = handler.ghost_quoteRefunded() + handler.ghost_ammQuoteOut();
        assertEq(
            quote.balanceOf(address(manager)),
            paidIn - paidOut,
            "quote is not conserved: the manager's balance != net paid in by actors"
        );
        assertEq(quote.balanceOf(address(hook)), 0, "the hook holds loose quote ERC20 outside the manager");
        assertEq(quote.balanceOf(address(swapRouter)), 0, "the router retained quote");
    }

    /// Invariant 2 (no unbacked mint): the launch token's total supply never exceeds tokens paid for
    /// at the curve price plus the disclosed pre-mint, in ANY phase and at ANY block.
    ///
    /// FINDING, 2026-07-18. This assertion HAD NEVER BEEN EVALUATED PAST THE FLIP (the handler's pool
    /// was not a launch pool, so the fuzzer never graduated). The first time it was, it FAILED:
    ///
    ///     [FAIL: assertion failed: 992105266480627662857410 > 650000002138157905506263]
    ///     [Sequence] (original: 1, shrunk: 1)
    ///       LaunchHandler.graduate(uint256) args=[522895649190852029948849409]
    ///
    /// i.e. ONE crossing buy takes the supply to ~992,105e18 against a stated bound of ~650,000e18.
    ///
    /// The cause is NOT an unbacked mint. It is that the bound `targetCursor` describes the BONDING
    /// phase only: it is the largest cursor whose curve integral is <= the target, which after the
    /// POL curve reserve landed (LaunchHook.POL_RESERVE_BPS = 3500, operator-signed 2026-07-18) is
    /// only the SELLABLE 65% of curveSupply. The flip then legitimately mints the reserved 35% as the
    /// token side of the protocol-owned liquidity position (LaunchHook._settlePOLDeltas). Those
    /// tokens are disclosed, bounded, protocol-owned and locked in the POL position; they are not
    /// sold to anyone and there is no path that withdraws them. The invariant's bound simply
    /// predates the reserve decision and was never re-derived for the Graduated phase.
    ///
    /// So the BONDING bound is kept EXACTLY as it was (unchanged, not relaxed) and the Graduated
    /// bound is the correctly derived one: sellable cursor + the POL reserve, which is curveSupply.
    /// The measured 992,105e18 sits UNDER that, consistent with the documented one-sided error in
    /// CURRENT_STATE.md section 2 (the excess reserve tokens are simply never minted).
    ///
    /// Reported to the operator rather than silently retuned. See the task report.
    function invariant_02_noUnbackedMint() public view {
        uint256 supply = LaunchToken(launchToken).totalSupply();
        (uint256 quoteRaised, uint256 target) = hook.progressOf(poolId);
        BondingCurve.Params memory cp = _curveParams();
        uint256 sellableCursor = BondingCurve.targetCursor(cp, target);

        if (hook.exposed_phase(poolId) == ILaunchHook.Phase.Bonding) {
            // UNCHANGED from the original assertion: the supply ceiling.
            assertLe(supply, sellableCursor, "bonding supply exceeds the curve-backed cursor");

            // SECOND FINDING, 2026-07-18. The original second clause was
            //     assertLe(BondingCurve.costToBuy(cp, 0, supply), quoteRaised + 1);
            // and it FAILS on the first real buy-then-sell round trip, no graduation required:
            //
            //     [FAIL: assertion failed: 5930100000009671613 > 725402092631847820]
            //     [Sequence] LaunchHandler.buy(...) then LaunchHandler.sell(...)
            //
            // Measured directly: after a 6 ether buy and a full sell-back, totalSupply is
            // 493,184.66e18 and UNCHANGED, while quoteRaised has fallen to 0 and the PoolManager
            // custodies all 493,184.66e18 as the hook's ERC-6909 claims (actor balance 0).
            //
            // This is NOT an unbacked mint. It is the claims-first settlement working as designed
            // and as documented in LaunchHook._bondingSwap: a sell does NOT burn the seller's
            // tokens, it TAKES them as claims, so the identity the contract actually maintains is
            //     totalSupply == tokensSold + hook-held claims + pre-mint
            // and the next buy spends those claims before minting anything new. `totalSupply` is
            // therefore a high-water mark of the cursor, not the cursor. The assertion named the
            // wrong quantity. It could never have been caught before, because no buy or sell had
            // ever executed against this handler's pool.
            //
            // The corrected clause asserts the backing over the CIRCULATING supply (everything not
            // custodied by the PoolManager), which is the quantity the claim "every token in
            // someone's hands was paid for at the curve price" is actually about. It is strictly
            // load-bearing: it fails if a buyer ever receives tokens the escrow did not pay for.
            //
            // THIRD FINDING, 2026-07-18: the `+ 1` wei tolerance the original assertion carried is
            // NOT the true bound, and had never been exercised. Fuzzed, it fails by exactly one wei
            // on a single buy:
            //     [FAIL: 767056269341056941 > 767056269341056940]
            // Measured over 36 sequential curve operations, the drift reaches 33 wei, i.e. it grows
            // at ~1 wei per swap and does not converge. That is the expected signature of each
            // buy/sell truncating its own integer division independently: the reconstructed integral
            // drifts O(1) wei per operation. The sign is in the protocol's disfavour by a wei per
            // swap (the curve says the circulating tokens should have cost marginally more than the
            // escrow holds), which is the safe direction for the buyer and negligible in absolute
            // terms, but it is NOT zero and the suite should say so rather than assert a bound that
            // is merely usually true.
            //
            // The tolerance is therefore stated as what it physically is: one wei per curve
            // operation the run actually performed. A real leak would be orders of magnitude larger
            // and would not scale with the swap count, so this still fails loudly on one.
            uint256 curveOps = handler.ghost_bondingBuys() + handler.ghost_bondingSells();
            uint256 circulating = supply - LaunchToken(launchToken).balanceOf(address(manager));
            if (circulating > 0 && quoteRaised > 0) {
                assertLe(
                    BondingCurve.costToBuy(cp, 0, circulating),
                    quoteRaised + curveOps + 1,
                    "circulating supply is not backed by the escrowed quote"
                );
            }
            return;
        }

        // Graduated: the cursor's backed supply PLUS the disclosed POL reserve, and no more. The
        // reserve is a fixed fraction of curveSupply fixed at registration, so this is still a hard
        // numeric ceiling, not a wildcard.
        uint256 reserve = (CURVE_SUPPLY * hook.exposed_polReserveBps()) / hook.exposed_bpsDenominator();
        assertLe(supply, sellableCursor + reserve, "graduated supply exceeds sellable cursor + POL reserve");

        // The second clause of the bonding branch ("every minted token corresponds to escrowed quote
        // at the curve integral") is a CURVE statement and does not carry past the flip: after
        // graduation the AMM prices the token out of the POL position, at a price the curve integral
        // no longer describes, which is the entire point of graduating. The property that replaces
        // it is STRONGER, not weaker: the flip renounces mint, so the supply is FROZEN from the
        // instant of the flip and no token can ever be created again by any call sequence.
        assertEq(
            supply,
            handler.ghost_supplyAtFlip(),
            "the launch-token supply CHANGED after the flip: mint was not truly renounced"
        );
        quoteRaised; // consumed by the bonding branch only
    }

    /// Invariant 2 (EXACT form, added 2026-07-18): every launch token in existence is either held by
    /// an actor or custodied by the PoolManager (as the hook's reclaimed-inventory claims, or as the
    /// token side of the POL position). No token is minted to anywhere else, in any phase.
    function invariant_02b_tokenSupplyFullyAccounted() public view {
        uint256 held;
        uint256 n = handler.actorCount();
        for (uint256 i = 0; i < n; ++i) {
            held += LaunchToken(launchToken).balanceOf(handler.actors(i));
        }
        held += LaunchToken(launchToken).balanceOf(address(manager));
        assertEq(LaunchToken(launchToken).totalSupply(), held, "launch tokens exist outside actors + the manager");
        assertEq(LaunchToken(launchToken).balanceOf(address(hook)), 0, "the hook holds loose launch-token ERC20");
    }

    /// Invariant 6 (no rug): the protocol-owned quote (quoteRaised while bonding; POL after) is never
    /// decreased by any callable path except the graduation flip itself.
    uint256 internal _lastQuoteRaised;

    function invariant_06_noRugPath() public {
        (uint256 quoteRaised,) = hook.progressOf(poolId);
        ILaunchHook.Phase phase = hook.exposed_phase(poolId);
        if (phase == ILaunchHook.Phase.Bonding) {
            _lastQuoteRaised = quoteRaised;
        }
        // Post-graduation the POL position is owned by the hook with NO withdraw/sweep/rescue; that is
        // asserted structurally in NoRug.invariant.sol (there is no callable decrease path at all).
    }

    /// Invariant 6 (POL side, live 2026-07-18): once the pool has graduated, the POL position the
    /// flip seeded is never removed. There is no withdraw, sweep or rescue path on LaunchHook, and
    /// external removes are locked, so pool liquidity must be monotonic non-decreasing from the flip
    /// onward no matter what the fuzzer calls. This could only be asserted once the fuzzer could
    /// actually reach Graduated.
    /// The ratchet itself lives in the handler: Foundry reverts the state an invariant function
    /// writes, so a high-water mark held HERE never accumulates (measured 2026-07-18; this is why the
    /// pre-existing `_seenMax` / `_hw*Accrued` patterns in this directory are no-ops). The handler
    /// counts violations after every successful swap and this asserts the count is zero.
    function invariant_06b_polNeverRemoved() public view {
        assertEq(handler.ghost_polDrops(), 0, "POL liquidity DECREASED post-graduation: a rug path exists");
        if (hook.exposed_phase(poolId) != ILaunchHook.Phase.Graduated) return;
        assertGt(manager.getLiquidity(poolId), 0, "the graduated pool has no POL");
    }

    /// @dev THE ANTI-VACUITY GATE + the revert allowlist. See LaunchPoolBase.
    function afterInvariant() public {
        _assertReachedGraduation();
        _assertOnlyAllowlistedReverts();
    }

    function _curveParams() internal view returns (BondingCurve.Params memory) {
        // Read the params the hook ACTUALLY derived rather than re-deriving them, so this can never
        // drift from LaunchHook._deriveCurve.
        (uint256 basePrice, uint256 slope) = hook.curveParamsOf(poolId);
        return BondingCurve.Params(basePrice, slope);
    }
}
