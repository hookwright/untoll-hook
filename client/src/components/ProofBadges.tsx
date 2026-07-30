import { Phase } from "@/config/contracts";
import "./ProofBadges.css";

/*
 * ProofBadges: the machine-readable safety story rendered for humans (spec 1.9).
 * Each badge reflects an on-chain fact the subgraph reads from events, NOT a marketing
 * claim. a fact that is only true post-graduation shows as "pending"
 * before it, never as already-achieved. Non-custodial framing throughout; no "reviewed"
 * or "mainnet" badge is ever shown (this is testnet).
 */

interface ProofState {
  mintRenounced: boolean; // from Graduated event / on-chain renounce
  polSeeded: boolean; // POL position seeded at graduation
  phase: Phase;
}

export function ProofBadges({ mintRenounced, polSeeded }: ProofState) {
  // `phase` is part of ProofState for callers' clarity; badge truth is driven by the
  // concrete on-chain facts (mintRenounced, polSeeded) plus the structural properties.
  const badges = [
    {
      key: "no-migration",
      label: "No migration",
      on: true, // structural: same PoolId for the launch's whole life, always true
      done: "Same pool for its whole life. Graduation is a phase flip, not a move.",
      pending: "Same pool for its whole life. Graduation is a phase flip, not a move.",
    },
    {
      key: "mint-renounced",
      label: "Mint renounced",
      on: mintRenounced,
      done: "Mint authority is permanently renounced. No new supply can be created.",
      pending: "Mint is gated to the hook and is renounced inside the graduation flip.",
    },
    {
      key: "pol-locked",
      label: "Liquidity kept in the pool",
      on: polSeeded,
      done: "Liquidity was seeded into the pool at graduation and is not withdrawable by an admin.",
      pending: "At graduation, raised funds seed liquidity into this same pool.",
    },
    {
      key: "non-custodial",
      label: "Non-custodial",
      on: true, // structural property of the design
      done: "No admin can drain or redirect funds, liquidity, or the reward pool. Pause only stops new launches.",
      pending: "No admin can drain or redirect funds, liquidity, or the reward pool. Pause only stops new launches.",
    },
  ];

  return (
    <div className="lh-proofs" role="list" aria-label="On-chain safety facts">
      {badges.map((b) => {
        const active = b.on;
        return (
          <div
            key={b.key}
            role="listitem"
            className={`lh-proof${active ? " lh-proof--on" : " lh-proof--pending"}`}
            title={active ? b.done : b.pending}
          >
            <span className="lh-proof__check" aria-hidden="true">
              {active ? "✓" : "…"}
            </span>
            <div>
              <div className="lh-proof__label">{b.label}</div>
              <div className="lh-proof__desc">{active ? b.done : b.pending}</div>
            </div>
          </div>
        );
      })}
    </div>
  );
}
