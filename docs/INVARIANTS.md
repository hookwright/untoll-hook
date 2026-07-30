# UNTOLL hook: invariants overview

The security model is written as 25 invariants (13 core + a 12-item flywheel addendum) and exercised
by the test suite. This document is the prose overview and the severity taxonomy; the authoritative,
always-current map of **invariant to test file/function to status** is the header of
[`contracts/test/Invariants.t.sol`](../contracts/test/Invariants.t.sol).

> These properties are asserted by the suite against the implemented surface. Some are
> proven only in part today: their end-to-end halves are gated behind the two settlement seams in
> [`ARCHITECTURE.md`](ARCHITECTURE.md) Section 7. The suite never marks a gated property as a false
> green; it asserts the seam boundary and is switched to the full property when the seam is authored.

## Severity / status taxonomy

Findings and properties carry a short tag used throughout the code comments and the invariant map:

- **C / H / M / L**: Critical / High / Medium / Low severity of a resolved finding (e.g. `C1`, `M4`).
  These are the design-review findings the current code already addresses; the tag is a cross-reference.
- **NF**: a non-functional / structural requirement (e.g. `NF2`, the creator-own-pool wash exclusion).
- **RUNS**: proven today against authored code (no seam dependency).
- **SEAM**: written; the end-to-end proof is gated on a settlement seam. Asserts the seam boundary today.
- **UNIMPL**: written; the feature is a Model B contract not in this repo (Model A first).
- **SIM**: the load-bearing question is a Phase-2 economic sim or the external review, not a pure
  Foundry property. The suite covers the on-chain mechanism, not the economics.

## The 25 invariants

**Curve + graduation (1-6)**

1. **Conservation (curve loop).** Over any buy/sell, `grossQuoteIn == quoteSpent(curve) + fee + refund`.
2. **No unbacked mint.** Supply is only minted by the hook along the curve or as disclosed pre-mint; it
   stays backed by escrow.
3. **Flip atomicity + reentrancy.** Graduation is all-or-nothing inside the crossing swap, guarded by a
   transient all-entry-point lock; any revert leaves `Bonding` with zero mutation.
4. **No straddle.** A crossing buy fills exactly to the graduation cursor and refunds the remainder; it
   never straddles the boundary.
5. **AMM opening == curve terminal price.** POL is seeded at the curve's terminal marginal price so
   there is no discontinuity to arbitrage at graduation.
6. **No withdraw/sweep/rescue (no rug).** No path reaches POL, curve reserves, user funds, the reward
   pool, or the creator accrual.

**Governance surface (7-13)**

7. **Pause blast radius.** Pause blocks new launches only; existing launches keep trading and can
   graduate. Bounded, auto-expiring, no fund authority.
8. **Fee-sink isolation.** A malicious bucket-4 sink cannot reach other buckets or the swap path.
9. **Param immutability post-init.** `registerLaunch` is the only write of a launch's parameters.
10. **Per-wallet cap + decaying fee.** The anti-sniper premium decays monotonically over the snipe
    window; the buy cap is enforced per sender, which in v4 is a router, not the end-user (see the open attribution defect in the architecture notes).
11. **Fixed cap / mint renounced.** Mint is renounced at graduation (Model B fixed-supply token is out
    of repo).
12. **Model B governance bounds** (Model B, out of repo).
13. **Burn-swap slippage bound** (Model B BuyAndBurnSink, out of repo).

**The four-bucket flywheel (14-25)**

14. **Split conservation.** The four bucket shares sum exactly to the fee; rounding dust routes to the
    treasury, never minted, never lost.
15. **Accrue-only swap path.** The swap makes no external call; every recipient pulls.
16. **Steady-state (Graduated) reentrancy.** The post-graduation splitter is guarded distinctly from the
    flip; effects precede any interaction.
17. **Graduated-swap delta settlement** (v4 flash-accounting; review-layer).
18. **Creator-cut anti-grief.** The creator index is high-precision so micro-swap spam cannot round the
    cut to zero.
19. **Participation-reward conservation.** Claimed value never exceeds the reward pool an epoch took in.
20. **Pull-based O(1) distribution.** No function iterates the participant set; each participant pulls,
    O(1) per claim, unclaimed rolling forward.
21. **Multiplier times zero == zero.** An idle staker with zero activity earns zero; rewards are for
    active participation (the securities-load-bearing property).
22. **Stake-timing / no flash-stake.** Time-weighted stake cannot be captured by a flash-stake at claim.
23. **Stacked anti-wash.** A creator's own-pool volume earns no participation score; a stacked wash is
    net-negative.
24. **Reward-pool + creator non-custody.** No admin path decreases the reward pool or creator accrual.
25. **Referral bind integrity.** First-touch, non-rebindable, self-referral rejected, bound from the
    user's own transaction so no third party can front-run the bind.

## Genuinely hard to express (flagged, not faked)

- Invariants 5 (continuity) and 17 (delta settlement) depend on v4 flash-accounting composition with
  arbitrary third-party routers, which is the external review's call, not a property the suite can fully
  close.
- Invariants 22/23 have a Foundry-provable mechanism half (covered here) and a Phase-2 tokenomics-sim
  half (is the time-weighting gameable at the margin; is the stacked wash net-negative in a thin epoch).
  Do not read the RUNS mark as closing the economic question.
- Invariants 11/12/13 are Model B (the platform token + BuyAndBurnSink), out of this repo under the
  Model-A-first scope.
