import { formatUnits } from "viem";

/*
 * Formatting helpers. Numbers in a trading UI must be legible and honest:
 * tabular figures, sane rounding, and NEVER a fabricated precision the data lacks.
 */

export function fmtQuote(wei: string | bigint | undefined, decimals = 18, dp = 4): string {
  if (wei === undefined) return "-"; // placeholder for an unknown value
  const n = Number(formatUnits(BigInt(wei), decimals));
  if (n === 0) return "0";
  if (n < 0.0001) return "<0.0001";
  return n.toLocaleString(undefined, { maximumFractionDigits: dp });
}

export function fmtToken(wei: string | bigint | undefined, decimals = 18): string {
  if (wei === undefined) return "-";
  const n = Number(formatUnits(BigInt(wei), decimals));
  return n.toLocaleString(undefined, { maximumFractionDigits: 2 });
}

export function fmtPct(bps: number | undefined): string {
  if (bps === undefined) return "-";
  return `${(bps / 100).toLocaleString(undefined, { maximumFractionDigits: 2 })}%`;
}

export function pctOf(part: string | bigint, whole: string | bigint): number {
  const w = BigInt(whole);
  if (w === 0n) return 0;
  const p = BigInt(part);
  // integer-safe percentage to 2dp
  return Number((p * 10000n) / w) / 100;
}

export function shortAddr(addr: string | undefined): string {
  if (!addr || addr.length < 10) return addr ?? "-";
  return `${addr.slice(0, 6)}…${addr.slice(-4)}`;
}

export function fmtTimeAgo(unixSec: string | number): string {
  const then = Number(unixSec) * 1000;
  const diff = Date.now() - then;
  const m = Math.floor(diff / 60000);
  if (m < 1) return "just now";
  if (m < 60) return `${m}m ago`;
  const h = Math.floor(m / 60);
  if (h < 24) return `${h}h ago`;
  return `${Math.floor(h / 24)}d ago`;
}
