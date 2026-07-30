import { fmtQuote, pctOf } from "@/lib/format";
import "./GraduationBar.css";

/*
 * GraduationBar: progress-to-graduation, the headline "how close is this launch" read.
 * Refactoring UI: use a bar for a bounded ratio, label the ends, show the raw numbers too
 * so the bar is honest and not just decorative. Value comes from progressOf / the subgraph.
 */

export function GraduationBar({
  quoteRaised,
  graduationTarget,
  quoteSymbol = "ETH",
}: {
  quoteRaised: string;
  graduationTarget: string;
  quoteSymbol?: string;
}) {
  const pct = Math.min(100, pctOf(quoteRaised, graduationTarget));
  const near = pct >= 90;
  return (
    <div className="lh-gradbar">
      <div className="lh-gradbar__head">
        <span className="lh-gradbar__title">Progress to graduation</span>
        <span className="lh-gradbar__pct tabular">{pct.toFixed(1)}%</span>
      </div>
      <div
        className="lh-gradbar__track"
        role="progressbar"
        aria-valuenow={Math.round(pct)}
        aria-valuemin={0}
        aria-valuemax={100}
        aria-label="Progress to graduation"
      >
        <div
          className={`lh-gradbar__fill${near ? " lh-gradbar__fill--near" : ""}`}
          style={{ width: `${pct}%` }}
        />
      </div>
      <div className="lh-gradbar__nums tabular">
        <span>
          {fmtQuote(quoteRaised)} {quoteSymbol} raised
        </span>
        <span className="lh-gradbar__target">
          target {fmtQuote(graduationTarget)} {quoteSymbol}
        </span>
      </div>
    </div>
  );
}
