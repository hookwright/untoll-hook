import { useState } from "react";
import { useAccount } from "wagmi";
import type { Hex } from "viem";
import { Card, Button, Notice } from "./ui/primitives";
import { Phase } from "@/config/contracts";
import { fmtPct } from "@/lib/format";
import "./TradePanel.css";

/*
 * TradePanel: buy/sell against the curve (bonding) or the pool (graduated).
 * The bonding buy/sell routes through the v4 swap path. The exact swap-router entry the
 * client should call is NOT in the drafted interfaces yet, so this panel builds and shows
 * the trade intent and estimated fee, then gates the actual send behind an honest
 * "not-yet-wired" notice rather than faking a live transaction .
 * When the router surface lands (see README handoff), wire `submit` to writeContract.
 */

export function TradePanel({
  poolId,
  phase,
  symbol,
  tradeFeeBps,
}: {
  poolId: Hex;
  phase: Phase;
  symbol: string;
  tradeFeeBps: number;
}) {
  const { isConnected } = useAccount();
  const [side, setSide] = useState<"buy" | "sell">("buy");
  const [amount, setAmount] = useState("");

  const graduating = phase === Phase.Graduating;
  const estFee = amount ? (Number(amount) * tradeFeeBps) / 10000 : 0;

  return (
    <Card>
      <div className="lh-tp__tabs" role="tablist" aria-label="Trade side">
        <button
          role="tab"
          aria-selected={side === "buy"}
          className={`lh-tp__tab lh-tp__tab--buy${side === "buy" ? " is-active" : ""}`}
          onClick={() => setSide("buy")}
        >
          Buy
        </button>
        <button
          role="tab"
          aria-selected={side === "sell"}
          className={`lh-tp__tab lh-tp__tab--sell${side === "sell" ? " is-active" : ""}`}
          onClick={() => setSide("sell")}
        >
          Sell
        </button>
      </div>

      <label className="lh-tp__amount">
        <span className="sr-only">Amount</span>
        <input
          type="number"
          min="0"
          step="0.001"
          inputMode="decimal"
          placeholder="0.0"
          value={amount}
          onChange={(e) => setAmount(e.target.value)}
          disabled={graduating}
        />
        <span className="lh-tp__unit">{side === "buy" ? "ETH" : symbol}</span>
      </label>

      <div className="lh-tp__row tabular">
        <span>Trade fee</span>
        <span>
          {fmtPct(tradeFeeBps)} {estFee > 0 && <>· ~{estFee.toFixed(5)} ETH</>}
        </span>
      </div>
      <p className="lh-tp__feenote">
        The fee is split on-chain to the treasury, the creator, and active participants. It is never
        routed to a hidden wallet.
      </p>

      {graduating && (
        <Notice tone="testnet">Trading is paused for the moment while this launch graduates.</Notice>
      )}

      {!isConnected ? (
        <Notice tone="testnet">Connect a wallet to trade.</Notice>
      ) : (
        <Button
          variant={side === "buy" ? "buy" : "sell"}
          full
          disabled={graduating || !amount || Number(amount) <= 0}
          onClick={() => {
            /* wire to the v4 swap-router call once its surface is published, see README */
          }}
        >
          {side === "buy" ? "Buy" : "Sell"} {symbol}
        </Button>
      )}

      <Notice tone="info">
        Wiring note (testnet): the buy/sell send is pending the published swap-router entry for the
        curve. The panel computes the intent and fee now; the on-chain send lands when that contract
        detail is available.
      </Notice>
    </Card>
  );
}
