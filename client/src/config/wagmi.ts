import { getDefaultConfig } from "@rainbow-me/rainbowkit";
import { http } from "wagmi";
import { targetChain } from "./chains";

/*
 * wagmi + RainbowKit config. Non-custodial by construction: the user connects their own
 * wallet and signs their own transactions. The app never holds keys or funds and never
 * asks the user to trust an admin with funds (a hard constraint).
 */

const projectId = import.meta.env.VITE_WALLETCONNECT_PROJECT_ID ?? "";

export const wagmiConfig = getDefaultConfig({
  appName: "LaunchHook (testnet)",
  projectId: projectId || "MISSING_WALLETCONNECT_PROJECT_ID",
  chains: [targetChain],
  transports: {
    [targetChain.id]: http(),
  },
  ssr: false,
});
