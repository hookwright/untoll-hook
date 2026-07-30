import { useMemo } from "react";
import type { TradeRow } from "@/lib/subgraph";
import "./CurveChart.css";

/*
 * CurveChart: the live bonding-curve price chart. Hand-rolled inline SVG, NO charting
 * dependency (a bonding curve is a smooth monotone line and
 * a scatter of trade prices; that does not justify a 100kb chart lib). Renders:
 *   - the theoretical curve (price as a function of tokens sold),
 *   - the executed trade prices from the subgraph (buys teal, sells red),
 *   - the current position marker,
 *   - a graduation line at the target.
 * The curve shape here is a display approximation of the on-chain integral; the exact
 * curve math lives in contracts/src/curve/BondingCurve.sol. Flagged in README as needing
 * the precise curve formula from the contract author so the plotted line matches on-chain.
 */

const W = 640;
const H = 260;
const PAD = { l: 44, r: 16, t: 16, b: 28 };

export function CurveChart({
  trades,
  quoteRaised,
  graduationTarget,
}: {
  trades: TradeRow[];
  quoteRaised: string;
  graduationTarget: string;
}) {
  const model = useMemo(() => {
    const target = Number(graduationTarget) || 1;
    const raised = Number(quoteRaised) || 0;
    const progress = Math.min(1, raised / target);

    // Display curve: monotone increasing price vs progress. Approximation only.
    const N = 60;
    const curve: { x: number; y: number }[] = [];
    for (let i = 0; i <= N; i++) {
      const t = i / N; // progress 0..1
      const price = 0.15 + 0.85 * (t * t); // convex, illustrative shape
      curve.push({ x: t, y: price });
    }

    const prices = trades
      .map((tr) => Number(tr.priceQuotePerToken))
      .filter((p) => Number.isFinite(p) && p > 0);
    const maxPrice = Math.max(1, ...curve.map((c) => c.y), ...prices);

    const plotW = W - PAD.l - PAD.r;
    const plotH = H - PAD.t - PAD.b;
    const sx = (t: number) => PAD.l + t * plotW;
    const sy = (p: number) => PAD.t + plotH - (p / maxPrice) * plotH;

    const curvePath = curve
      .map((c, i) => `${i === 0 ? "M" : "L"}${sx(c.x).toFixed(1)},${sy(c.y).toFixed(1)}`)
      .join(" ");

    // area under curve up to current progress (the "filled" bonding region)
    const filled = curve.filter((c) => c.x <= progress);
    const areaPath =
      filled.length > 1
        ? `M${sx(0)},${sy(0)} ` +
          filled.map((c) => `L${sx(c.x).toFixed(1)},${sy(c.y).toFixed(1)}`).join(" ") +
          ` L${sx(progress).toFixed(1)},${sy(0)} Z`
        : "";

    const tradeDots = trades
      .map((tr, i) => {
        const t = trades.length > 1 ? i / (trades.length - 1) : progress;
        const p = Number(tr.priceQuotePerToken);
        if (!Number.isFinite(p) || p <= 0) return null;
        return { cx: sx(t * progress), cy: sy(p), buy: tr.isBuy };
      })
      .filter(Boolean) as { cx: number; cy: number; buy: boolean }[];

    return {
      curvePath,
      areaPath,
      tradeDots,
      marker: { x: sx(progress), y: sy(0.15 + 0.85 * progress * progress) },
      gradLineX: sx(1),
    };
  }, [trades, quoteRaised, graduationTarget]);

  return (
    <div className="lh-chart">
      <svg viewBox={`0 0 ${W} ${H}`} role="img" aria-label="Bonding curve price chart" width="100%">
        {/* axes */}
        <line x1={PAD.l} y1={H - PAD.b} x2={W - PAD.r} y2={H - PAD.b} className="lh-chart__axis" />
        <line x1={PAD.l} y1={PAD.t} x2={PAD.l} y2={H - PAD.b} className="lh-chart__axis" />

        {/* filled bonding region */}
        {model.areaPath && <path d={model.areaPath} className="lh-chart__area" />}

        {/* the curve */}
        <path d={model.curvePath} className="lh-chart__curve" />

        {/* graduation line */}
        <line
          x1={model.gradLineX}
          y1={PAD.t}
          x2={model.gradLineX}
          y2={H - PAD.b}
          className="lh-chart__grad"
        />
        <text x={model.gradLineX - 4} y={PAD.t + 10} textAnchor="end" className="lh-chart__gradlabel">
          graduation
        </text>

        {/* executed trades */}
        {model.tradeDots.map((d, i) => (
          <circle
            key={i}
            cx={d.cx}
            cy={d.cy}
            r={2.6}
            className={d.buy ? "lh-chart__buy" : "lh-chart__sell"}
          />
        ))}

        {/* current position marker */}
        <circle cx={model.marker.x} cy={model.marker.y} r={4.5} className="lh-chart__marker" />

        {/* axis labels */}
        <text x={PAD.l} y={H - 8} className="lh-chart__tick">
          0
        </text>
        <text x={W - PAD.r} y={H - 8} textAnchor="end" className="lh-chart__tick">
          supply sold
        </text>
        <text x={6} y={PAD.t + 8} className="lh-chart__tick">
          price
        </text>
      </svg>
      <p className="lh-chart__note">
        Curve shape shown is an approximation for display. On-chain price is set by the pool.
      </p>
    </div>
  );
}
