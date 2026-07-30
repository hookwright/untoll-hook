import { Card, Notice } from "./ui/primitives";
import { fmtPct } from "@/lib/format";

/*
 * AntiSniperNotice: shows the anti-sniper window state during Bonding (spec 1.6).
 * The early-block punitive fee decays linearly from snipeStartBps to tradeFeeBps over
 * snipeWindow blocks, and that tax routes to the pool's liquidity, not to the team.
 * Copy states this plainly so a normal buyer understands why an early fee may be higher.
 * The live per-block current fee comes from the contract (_currentFeeBps) once available;
 * until then this shows the configured start/end and the window, which the subgraph has.
 */

export function AntiSniperNotice({
  snipeWindow,
  snipeStartBps,
  tradeFeeBps,
  launchBlock,
}: {
  snipeWindow: string;
  snipeStartBps: number;
  tradeFeeBps: number;
  launchBlock: string;
}) {
  const windowBlocks = Number(snipeWindow);
  if (!windowBlocks) return null;

  return (
    <Card title="Anti-sniper window" subtitle="Active for the first blocks after launch.">
      <p className="lh-asn__body">
        For the first {windowBlocks} blocks after launch, early buys pay a higher, decaying fee that
        starts at {fmtPct(snipeStartBps)} and falls to the normal {fmtPct(tradeFeeBps)}. That extra
        fee is added to the pool's liquidity, deepening it for holders, not paid to the team.
      </p>
      <Notice tone="info">
        Launch block {launchBlock}. The exact fee for the current block is set on-chain; this window
        exists to make an early snipe expensive, not to prohibit trading.
      </Notice>
    </Card>
  );
}
