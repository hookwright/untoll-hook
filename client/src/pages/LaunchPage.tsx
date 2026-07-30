import { useState } from "react";
import { useAccount } from "wagmi";
import { formatEther } from "viem";
import { Card, Button, Field, Notice, Stat } from "@/components/ui/primitives";
import { ProofBadges } from "@/components/ProofBadges";
import { Phase } from "@/config/contracts";
import { useCreationFee, useLaunchToken, type LaunchForm } from "@/hooks/useLaunchToken";
import "./LaunchPage.css";

/*
 * Launch page: one-click create. Name/symbol + curve params -> TokenFactory.launch.
 * Shows the creation fee BEFORE signing. Advanced params are collapsed behind sensible
 * PROPOSED defaults (Don't Make Me Think: the common path is name + symbol + target;
 * the rest is optional). The bucket split default mirrors the manifest PROPOSED 35/30/25/10,
 * clearly labelled PROPOSED, not locked (pending final parameters).
 */

const DEFAULT_FORM: LaunchForm = {
  name: "",
  symbol: "",
  graduationTargetEth: "10",
  tradeFeeBps: 100, // PROPOSED 1.00%, pending the sustainability sim
  snipeWindowBlocks: 20,
  snipeStartBps: 900, // decays to tradeFeeBps over the window
  perWalletCapBps: 100, // 1% of target per sender in the early window
  creatorAllocationBps: 0, // disclosed pre-mint, default 0, never silent
  bucketBps: [3500, 3000, 2500, 1000], // PROPOSED ops/creator/participation/buyback
};

export function LaunchPage() {
  const { isConnected } = useAccount();
  const [form, setForm] = useState<LaunchForm>(DEFAULT_FORM);
  const [showAdvanced, setShowAdvanced] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [txHash, setTxHash] = useState<string | null>(null);

  const { data: creationFee } = useCreationFee();
  const { launch, isPending } = useLaunchToken();

  const feeLabel =
    creationFee !== undefined ? `${formatEther(creationFee as bigint)} ETH` : "read from factory";

  const bucketSum = form.bucketBps.reduce((a, b) => a + b, 0);
  const canSubmit =
    isConnected && form.name.trim() && form.symbol.trim() && Number(form.graduationTargetEth) > 0 && bucketSum === 10000;

  const onLaunch = async () => {
    setError(null);
    try {
      const fee = (creationFee as bigint | undefined) ?? 0n;
      const hash = await launch(form, fee);
      setTxHash(hash);
    } catch (e) {
      setError(e instanceof Error ? e.message : "Launch failed. Check your wallet and try again.");
    }
  };

  return (
    <div className="lh-launch grid-2">
      <Card title="Launch a token" subtitle="One transaction. Fair launch on the curve, then it graduates in place.">
        <Field label="Name" htmlFor="name" hint="The token name, e.g. My Community Coin.">
          <input
            id="name"
            value={form.name}
            maxLength={48}
            onChange={(e) => setForm({ ...form, name: e.target.value })}
            placeholder="My Community Coin"
          />
        </Field>

        <Field label="Symbol" htmlFor="symbol" hint="Ticker, 3 to 8 characters.">
          <input
            id="symbol"
            value={form.symbol}
            maxLength={8}
            onChange={(e) => setForm({ ...form, symbol: e.target.value.toUpperCase() })}
            placeholder="MCC"
          />
        </Field>

        <Field
          label="Graduation target"
          htmlFor="target"
          hint="Quote raised on the curve that triggers graduation into a normal pool."
        >
          <input
            id="target"
            type="number"
            min="0"
            step="0.1"
            value={form.graduationTargetEth}
            onChange={(e) => setForm({ ...form, graduationTargetEth: e.target.value })}
          />
        </Field>

        <button className="lh-launch__advtoggle" onClick={() => setShowAdvanced((v) => !v)} type="button">
          {showAdvanced ? "Hide" : "Show"} advanced settings
        </button>

        {showAdvanced && (
          <div className="lh-launch__advanced">
            <Field label="Trade fee (bps)" hint="PROPOSED 100 = 1.00%. Not yet locked.">
              <input
                type="number"
                value={form.tradeFeeBps}
                onChange={(e) => setForm({ ...form, tradeFeeBps: Number(e.target.value) })}
              />
            </Field>
            <Field
              label="Anti-sniper window (blocks)"
              hint="Early-block buys pay a decaying punitive fee that deepens the pool, not the team."
            >
              <input
                type="number"
                value={form.snipeWindowBlocks}
                onChange={(e) => setForm({ ...form, snipeWindowBlocks: Number(e.target.value) })}
              />
            </Field>
            <Field
              label="Creator allocation (bps)"
              hint="Optional disclosed pre-mint. Default 0. Whatever you set is emitted on-chain and shown to buyers, never silent."
            >
              <input
                type="number"
                value={form.creatorAllocationBps}
                onChange={(e) => setForm({ ...form, creatorAllocationBps: Number(e.target.value) })}
              />
            </Field>
            <Notice tone="info">
              Fee split (PROPOSED, pending final parameters): {form.bucketBps[0] / 100}% ops,
              {" "}
              {form.bucketBps[1] / 100}% creator, {form.bucketBps[2] / 100}% participation rewards,
              {" "}
              {form.bucketBps[3] / 100}% supply policy. Must sum to 100%.
            </Notice>
          </div>
        )}

        <div className="lh-launch__fee">
          <Stat label="Creation fee" value={feeLabel} hint="Paid once, when you launch." />
        </div>

        {!isConnected && <Notice tone="testnet">Connect a wallet to launch.</Notice>}
        {bucketSum !== 10000 && <Notice tone="warn">Fee split must sum to 100%.</Notice>}
        {error && <Notice tone="warn">{error}</Notice>}
        {txHash && (
          <Notice tone="info">
            Launch submitted. Transaction: <span className="mono">{txHash.slice(0, 18)}…</span>
          </Notice>
        )}

        <Button variant="primary" full disabled={!canSubmit || isPending} onClick={onLaunch}>
          {isPending ? "Confirm in your wallet…" : "Launch token"}
        </Button>
      </Card>

      <div className="lh-launch__side">
        <Card title="What you get" subtitle="Every launch inherits these on-chain properties.">
          <ProofBadges mintRenounced={false} polSeeded={false} phase={Phase.Bonding} />
          <p className="lh-launch__sidenote">
            The launch starts in Bonding. When it hits the target it graduates in place: liquidity is
            seeded into the same pool and mint is renounced, both in one transaction. After that the
            hook keeps splitting every trade fee back to the treasury, the creator, and active
            participants.
          </p>
        </Card>
      </div>
    </div>
  );
}
