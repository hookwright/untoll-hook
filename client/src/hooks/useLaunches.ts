import { useQuery } from "@tanstack/react-query";
import { gqlClient, LAUNCHES_QUERY, LAUNCH_DETAIL_QUERY } from "@/lib/subgraph";
import type { LaunchRow, TradeRow } from "@/lib/subgraph";

/*
 * Read hooks. History and aggregates come from the subgraph (fast, one round trip).
 * Live "claimable now" comes from the contract (see useRewards). This split keeps the
 * page snappy and the on-chain calls minimal.
 */

export function useLaunches() {
  return useQuery({
    queryKey: ["launches"],
    queryFn: async () => {
      const data = await gqlClient.request<{ launches: LaunchRow[] }>(LAUNCHES_QUERY);
      return data.launches;
    },
    refetchInterval: 15_000,
  });
}

export function useLaunchDetail(poolId: string | undefined) {
  return useQuery({
    queryKey: ["launch", poolId],
    enabled: Boolean(poolId),
    queryFn: async () => {
      const data = await gqlClient.request<{ launch: LaunchRow & {
        polTokensSeeded: string | null;
        mintRenounced: boolean;
        feeToTreasury: string;
        feeToCreator: string;
        feeToRewards: string;
        feeToSink: string;
      }; trades: TradeRow[] }>(LAUNCH_DETAIL_QUERY, { poolId });
      return data;
    },
    refetchInterval: 10_000,
  });
}
