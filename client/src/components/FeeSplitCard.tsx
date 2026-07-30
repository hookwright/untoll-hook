import { Card } from "./ui/primitives";
import { fmtQuote, pctOf } from "@/lib/format";
import "./FeeSplitCard.css";

/*
 * FeeSplitCard: the transparent four-bucket fee split, the locked centerpiece (spec 1.8).
 * Shows cumulative fees routed to each bucket from the subgraph's FeeSplit aggregation.
 * COPY RAILS: "participation rewards" (active), "supply policy" for bucket 4 (never
 * "buyback-for-price"), no yield/APY/returns anywhere. Every fee is a split of REALIZED
 * trading fees, not emissions, so nothing here implies a promised return.
 */

const BUCKETS = [
  { key: "treasury", label: "Ops & treasury", desc: "Protocol upkeep, reviews, incident reserve." },
  { key: "creator", label: "Creator cut", desc: "Paid to the creator on every trade, including after graduation." },
  {
    key: "rewards",
    label: "Participation rewards",
    desc: "Earned by active on-chain participation, not by holding.",
  },
  { key: "sink", label: "Supply policy", desc: "Optional buy-and-burn bucket. Off under the current model." },
] as const;

export function FeeSplitCard({
  feeToTreasury,
  feeToCreator,
  feeToRewards,
  feeToSink,
  totalFees,
}: {
  feeToTreasury: string;
  feeToCreator: string;
  feeToRewards: string;
  feeToSink: string;
  totalFees: string;
}) {
  const values: Record<string, string> = {
    treasury: feeToTreasury ?? "0",
    creator: feeToCreator ?? "0",
    rewards: feeToRewards ?? "0",
    sink: feeToSink ?? "0",
  };

  return (
    <Card
      title="Where the fees go"
      subtitle="Every trade fee is split on-chain. Fully transparent, no hidden wallet."
    >
      <div className="lh-fsc__total tabular">
        {fmtQuote(totalFees)} ETH split so far
      </div>
      <ul className="lh-fsc__list">
        {BUCKETS.map((b) => {
          const v = values[b.key];
          const pct = pctOf(v, totalFees);
          return (
            <li key={b.key} className="lh-fsc__row">
              <div className="lh-fsc__rowhead">
                <span className={`lh-fsc__dot lh-fsc__dot--${b.key}`} aria-hidden="true" />
                <span className="lh-fsc__label">{b.label}</span>
                <span className="lh-fsc__amt tabular">{fmtQuote(v)} ETH</span>
              </div>
              <div className="lh-fsc__bar" aria-hidden="true">
                <div className={`lh-fsc__barfill lh-fsc__barfill--${b.key}`} style={{ width: `${pct}%` }} />
              </div>
              <p className="lh-fsc__desc">{b.desc}</p>
            </li>
          );
        })}
      </ul>
    </Card>
  );
}
