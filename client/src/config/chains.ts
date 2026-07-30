import { defineChain } from "viem";

/*
 * Chain config. Robinhood Chain first, Base Sepolia fast-follow.
 * Values are read from env (VITE_*) with testnet placeholders. The chain id and RPC
 * are filled from the deploy; this file does NOT hard-code a mainnet endpoint.
 *
 */

const chainId = Number(import.meta.env.VITE_CHAIN_ID ?? 0);
const rpcUrl = import.meta.env.VITE_RPC_URL ?? "";
const explorerUrl = import.meta.env.VITE_BLOCK_EXPLORER_URL ?? "";
const chainName = import.meta.env.VITE_CHAIN_NAME ?? "Robinhood Chain (testnet)";

// A generic, env-driven chain definition so the same client targets RH-chain testnet
// or Base Sepolia by changing env only (code stays chain-agnostic, by design).
export const targetChain = defineChain({
  id: chainId || 999999, // placeholder until the deploy fills VITE_CHAIN_ID
  name: chainName,
  nativeCurrency: { name: "Ether", symbol: "ETH", decimals: 18 },
  rpcUrls: {
    default: { http: rpcUrl ? [rpcUrl] : [] },
  },
  blockExplorers: explorerUrl
    ? { default: { name: "Explorer", url: explorerUrl } }
    : undefined,
  testnet: true,
});
