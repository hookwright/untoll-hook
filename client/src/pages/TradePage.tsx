import { useParams } from "react-router-dom";
import type { Hex } from "viem";
import { useLaunchDetail } from "@/hooks/useLaunches";
import { CurveChart } from "@/components/CurveChart";
import { GraduationBar } from "@/components/GraduationBar";
import { PhaseBadge, PhaseStrip } from "@/components/PhaseBadge";
import { ProofBadges } from "@/components/ProofBadges";
import { TradePanel } from "@/components/TradePanel";
import { FeeSplitCard } from "@/components/FeeSplitCard";
import { AntiSniperNotice } from "@/components/AntiSniperNotice";
import { Card, Notice, Stat } from "@/components/ui/primitives";
import { Phase } from "@/config/contracts";
import { fmtQuote, shortAddr } from "@/lib/format";
import "./TradePage.css";

/*
 * Trade page: the core screen. Chart + phase + progress on the left, trade panel + safety
 * facts + fee split on the right. Every state (Bonding / Graduating / Graduated) is shown
 * explicitly (spec 1.4 / 1.5): the user always knows which phase they are trading in and
 * what that means, and the graduated state clearly says "normal AMM + splitter live".
 */

export function TradePage() {
  const { poolId } = useParams<{ poolId: string }>();
  const { data, isLoading, isError } = useLaunchDetail(poolId);

  if (isLoading) return <Notice tone="info">Loading launch…</Notice>;
  if (isError || !data?.launch)
    return (
      <Notice tone="warn">
        Could not load this launch. Check the pool id and that the subgraph is deployed.
      </Notice>
    );

  const l = data.launch;
  const trades = data.trades ?? [];
  const phase = l.phase as Phase;
  const graduated = phase === Phase.Graduated;
  const graduating = phase === Phase.Graduating;

  return (
    <div className="lh-trade">
      <header className="lh-trade__head">
        <div>
          <h1 className="lh-trade__name">
            {l.name} <span className="mono lh-trade__symbol">{l.symbol}</span>
          </h1>
          <p className="lh-trade__by">
            by {shortAddr(l.creator)} · <span className="mono">{shortAddr(l.token)}</span>
          </p>
        </div>
        <PhaseBadge phase={phase} showBlurb />
      </header>

      <PhaseStrip phase={phase} />

      <div className="grid-2">
        <div className="lh-trade__left">
          <Card>
            <CurveChart
              trades={trades}
              quoteRaised={l.quoteRaised}
              graduationTarget={l.graduationTarget}
            />
          </Card>

          {phase === Phase.Bonding && (
            <Card>
              <GraduationBar quoteRaised={l.quoteRaised} graduationTarget={l.graduationTarget} />
            </Card>
          )}

          {graduating && (
            <Notice tone="testnet">
              This launch is graduating right now. Liquidity is being seeded into the pool and mint is
              being renounced, all in one transaction. Trading resumes as a normal pool the moment it
              completes.
            </Notice>
          )}

          {graduated && (
            <Card title="Graduated" subtitle="Curve off, normal AMM on the same pool, fee splitter live.">
              <div className="lh-trade__gradstats">
                <Stat label="Liquidity seeded" value={`${fmtQuote(l.polQuoteSeeded ?? "0")} ETH`} accent />
                <Stat label="Mint" value={l.mintRenounced ? "Renounced" : "Renouncing"} />
                <Stat label="Total volume" value={`${fmtQuote(l.totalVolume)} ETH`} />
              </div>
            </Card>
          )}

          <Card title="On-chain safety facts">
            <ProofBadges
              mintRenounced={Boolean(l.mintRenounced)}
              polSeeded={Boolean(l.polQuoteSeeded && l.polQuoteSeeded !== "0")}
              phase={phase}
            />
          </Card>
        </div>

        <div className="lh-trade__right">
          {phase === Phase.Bonding && (
            <AntiSniperNotice
              snipeWindow={l.snipeWindow}
              snipeStartBps={l.snipeStartBps}
              tradeFeeBps={l.tradeFeeBps}
              launchBlock={l.launchBlock}
            />
          )}

          <TradePanel
            poolId={poolId as Hex}
            phase={phase}
            symbol={l.symbol}
            tradeFeeBps={l.tradeFeeBps}
          />

          <FeeSplitCard
            feeToTreasury={l.feeToTreasury}
            feeToCreator={l.feeToCreator}
            feeToRewards={l.feeToRewards}
            feeToSink={l.feeToSink}
            totalFees={l.totalFees}
          />
        </div>
      </div>
    </div>
  );
}
