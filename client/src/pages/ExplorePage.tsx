import { Link } from "react-router-dom";
import { useLaunches } from "@/hooks/useLaunches";
import { PhaseBadge } from "@/components/PhaseBadge";
import { GraduationBar } from "@/components/GraduationBar";
import { Card, Notice } from "@/components/ui/primitives";
import { Phase } from "@/config/contracts";
import { fmtQuote, fmtTimeAgo, shortAddr } from "@/lib/format";
import "./ExplorePage.css";

/*
 * Explore page: the launch feed. Each card is a one-glance read of a launch: name, phase,
 * progress, creator, volume. The whole card links to the trade page. Data from the subgraph.
 */

export function ExplorePage() {
  const { data: launches, isLoading, isError } = useLaunches();

  return (
    <div className="lh-explore">
      <div className="lh-explore__head">
        <div>
          <h1 className="lh-explore__title">Explore launches</h1>
          <p className="lh-explore__sub">
            Fair-launch tokens on the curve. Buys mint, sells burn, and each one graduates in place
            when it hits its target.
          </p>
        </div>
        <Link to="/launch" className="lh-explore__cta">
          Launch a token
        </Link>
      </div>

      {isLoading && <Notice tone="info">Loading launches from the indexer…</Notice>}
      {isError && (
        <Notice tone="warn">
          Could not reach the indexer. Set VITE_SUBGRAPH_URL in your env once the subgraph is
          deployed.
        </Notice>
      )}

      {launches && launches.length === 0 && (
        <Notice tone="info">No launches yet. Be the first to launch on testnet.</Notice>
      )}

      <div className="lh-explore__grid">
        {launches?.map((l) => (
          <Link key={l.id} to={`/t/${l.poolId}`} className="lh-launchcard-link">
            <Card>
              <div className="lh-launchcard__top">
                <div>
                  <div className="lh-launchcard__name">{l.name}</div>
                  <div className="lh-launchcard__symbol mono">{l.symbol}</div>
                </div>
                <PhaseBadge phase={l.phase as Phase} />
              </div>

              {l.phase === Phase.Bonding ? (
                <GraduationBar quoteRaised={l.quoteRaised} graduationTarget={l.graduationTarget} />
              ) : (
                <div className="lh-launchcard__graduated">
                  {l.phase === Phase.Graduated
                    ? "Graduated. Trading on a normal pool, fee splitter live."
                    : "Graduating now."}
                </div>
              )}

              <div className="lh-launchcard__meta tabular">
                <span>vol {fmtQuote(l.totalVolume)} ETH</span>
                <span>by {shortAddr(l.creator)}</span>
                <span>{fmtTimeAgo(l.createdAt)}</span>
              </div>
            </Card>
          </Link>
        ))}
      </div>
    </div>
  );
}
