import { Phase } from "@/config/contracts";
import "./PhaseBadge.css";

/*
 * PhaseBadge: the one component that answers "what state is this launch in?" at a glance.
 * Don't Make Me Think (Krug): the current state must be self-evident, never inferred.
 * Three first-class states mirror ILaunchHook.Phase exactly: Bonding / Graduating / Graduated.
 * Copy is honest about what each state means; no "live on mainnet" claim (this is testnet).
 */

const META: Record<Phase, { label: string; blurb: string; cls: string }> = {
  [Phase.Bonding]: {
    label: "Bonding",
    blurb: "Price discovery on the curve. Buys mint, sells burn.",
    cls: "bonding",
  },
  [Phase.Graduating]: {
    label: "Graduating",
    blurb: "Seeding liquidity in place. This happens in one transaction.",
    cls: "graduating",
  },
  [Phase.Graduated]: {
    label: "Graduated",
    blurb: "Normal AMM on the same pool. The fee splitter is live.",
    cls: "graduated",
  },
};

export function PhaseBadge({ phase, showBlurb = false }: { phase: Phase; showBlurb?: boolean }) {
  const m = META[phase] ?? META[Phase.Bonding];
  return (
    <span className={`lh-phase lh-phase--${m.cls}`} title={m.blurb}>
      <span className="lh-phase__dot" aria-hidden="true" />
      <span className="lh-phase__label">{m.label}</span>
      {showBlurb && <span className="lh-phase__blurb">{m.blurb}</span>}
    </span>
  );
}

// Full-width phase strip for the trade page header: shows all three, highlights current.
export function PhaseStrip({ phase }: { phase: Phase }) {
  const order: Phase[] = [Phase.Bonding, Phase.Graduating, Phase.Graduated];
  return (
    <div className="lh-phasestrip" role="group" aria-label="Launch phase">
      {order.map((p) => {
        const m = META[p];
        const state = p === phase ? "current" : p < phase ? "done" : "upcoming";
        return (
          <div key={p} className={`lh-phasestrip__step lh-phasestrip__step--${state}`}>
            <span className="lh-phasestrip__label">{m.label}</span>
          </div>
        );
      })}
    </div>
  );
}
