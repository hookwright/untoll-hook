import { useState } from "react";
import { useAccount } from "wagmi";
import type { Hex } from "viem";
import { Card, Button, Notice, Field, Stat } from "@/components/ui/primitives";
import { fmtQuote } from "@/lib/format";
import {
  useClaimableRewards,
  useClaimableCreatorFee,
  useCurrentEpoch,
  useClaims,
} from "@/hooks/useRewards";
import "./RewardsPage.css";

/*
 * Rewards page: the user's claimable ACTIVE-participation rewards and the creator's
 * claimable cut, both pull-based (the user pulls their own accrued balance; nothing is
 * pushed and no admin holds it). COPY RAILS: framed as rewards earned for active
 * participation, never a yield / APY / passive return / reflection. The claim reads a
 * pool id (a user typically arrives here from a launch page; this page also lets them
 * paste a pool id to check a specific launch).
 */

export function RewardsPage() {
  const { isConnected } = useAccount();
  const [poolId, setPoolId] = useState<string>("");
  const pid = (poolId && poolId.startsWith("0x") ? (poolId as Hex) : undefined);

  // Participation rewards accrue into epochs, so the claimable read and the claim are both
  // scoped to one. This page shows the epoch the pool is accruing into now; past epochs stay
  // claimable and a range claim exists for them (useClaims().claimRewardsRange).
  const { data: epoch } = useCurrentEpoch(pid);
  const currentEpoch = epoch as bigint | undefined;
  const { data: rewards } = useClaimableRewards(pid, currentEpoch);
  const { data: creatorFee } = useClaimableCreatorFee(pid);
  const { claimRewards, claimCreatorFee, isPending } = useClaims();
  const [msg, setMsg] = useState<string | null>(null);
  const [err, setErr] = useState<string | null>(null);

  const doClaim = async (fn: (p: Hex) => Promise<unknown>) => {
    if (!pid) return;
    setErr(null);
    setMsg(null);
    try {
      await fn(pid);
      setMsg("Claim submitted. Confirm it in your wallet.");
    } catch (e) {
      setErr(e instanceof Error ? e.message : "Claim failed.");
    }
  };

  return (
    <div className="lh-rewards">
      <header className="lh-rewards__head">
        <h1 className="lh-rewards__title">Rewards</h1>
        <p className="lh-rewards__sub">
          Rewards you earned by active participation: launching, trading, providing liquidity, and
          referring. You pull your own balance directly. No admin holds it, and nothing accrues from
          simply holding.
        </p>
      </header>

      <Field
        label="Launch pool id"
        htmlFor="pool"
        hint="Paste the pool id of a launch to check and claim. You usually arrive here from a launch page."
      >
        <input
          id="pool"
          value={poolId}
          onChange={(e) => setPoolId(e.target.value.trim())}
          placeholder="0x…"
          className="mono"
        />
      </Field>

      {!isConnected && <Notice tone="testnet">Connect a wallet to see your claimable balance.</Notice>}

      <div className="lh-rewards__grid">
        <Card title="Your participation rewards" subtitle="Earned by your on-chain activity on this launch.">
          <Stat
            label="Claimable now"
            value={`${fmtQuote(rewards as bigint | undefined)} ETH`}
            accent
            hint={
              currentEpoch === undefined
                ? "Accrued from your metered on-chain participation."
                : `Accrued from your metered on-chain participation in epoch ${currentEpoch}.`
            }
          />
          <Button
            variant="primary"
            full
            disabled={
              !isConnected ||
              !pid ||
              isPending ||
              currentEpoch === undefined ||
              !rewards ||
              (rewards as bigint) === 0n
            }
            onClick={() => doClaim((p) => claimRewards(p, currentEpoch as bigint))}
          >
            Claim rewards
          </Button>
        </Card>

        <Card title="Creator cut" subtitle="If you are this launch's creator, your share of every trade fee.">
          <Stat
            label="Claimable now"
            value={`${fmtQuote(creatorFee as bigint | undefined)} ETH`}
            accent
            hint="Accrues on every trade, including after graduation."
          />
          <Button
            variant="secondary"
            full
            disabled={!isConnected || !pid || isPending || !creatorFee || (creatorFee as bigint) === 0n}
            onClick={() => doClaim(claimCreatorFee)}
          >
            Claim creator cut
          </Button>
        </Card>
      </div>

      {msg && <Notice tone="info">{msg}</Notice>}
      {err && <Notice tone="warn">{err}</Notice>}

      <Notice tone="info">
        Both claims are pull-based and cost one transaction each. Your accrued balance rolls forward
        until you claim it. This is a design choice: a reverting recipient can never block a trade,
        because the trade path never pays anyone directly.
      </Notice>
    </div>
  );
}
