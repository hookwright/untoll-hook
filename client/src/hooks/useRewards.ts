import { useReadContract, useWriteContract, useAccount } from "wagmi";
import { addresses, launchHookAbi } from "@/config/contracts";
import type { Address, Hex } from "viem";

/*
 * Rewards + creator-cut hooks. Reads the "claimable now" values live from the hook, and
 * exposes the pull-based claim writes. FRAMING (a hard constraint): these are ACTIVE
 * participation rewards, never a yield / APY / passive return. The write functions are the
 * exact pull-based claims from ILaunchHook (claimRewards / claimCreatorFee): the user pulls
 * their own accrued balance; no admin pushes or holds it (non-custodial).
 */

// The epoch the pool is accruing into now. Rewards accrue per epoch, so every claimable read
// and every claim is scoped to one; there is no "all of it" call.
export function useCurrentEpoch(poolId: Hex | undefined) {
  return useReadContract({
    address: addresses.launchHook,
    abi: launchHookAbi,
    functionName: "currentEpoch",
    args: poolId ? [poolId] : undefined,
    query: { enabled: Boolean(poolId), refetchInterval: 12_000 },
  });
}

export function useClaimableRewards(poolId: Hex | undefined, epochIndex: bigint | undefined) {
  const { address } = useAccount();
  const ready = Boolean(poolId && address && epochIndex !== undefined);
  return useReadContract({
    address: addresses.launchHook,
    abi: launchHookAbi,
    functionName: "claimableRewards",
    args: ready ? [poolId as Hex, address as Address, epochIndex as bigint] : undefined,
    query: { enabled: ready, refetchInterval: 12_000 },
  });
}

export function useClaimableCreatorFee(poolId: Hex | undefined) {
  return useReadContract({
    address: addresses.launchHook,
    abi: launchHookAbi,
    functionName: "claimableCreatorFee",
    args: poolId ? [poolId] : undefined,
    query: { enabled: Boolean(poolId), refetchInterval: 12_000 },
  });
}

// Pull-based claim writes. One tx per claim, O(1) on-chain (accrue-only design).
export function useClaims() {
  const { writeContractAsync, isPending } = useWriteContract();

  const claimRewards = (poolId: Hex, epochIndex: bigint) =>
    writeContractAsync({
      address: addresses.launchHook,
      abi: launchHookAbi,
      functionName: "claimRewards",
      args: [poolId, epochIndex],
    });

  // The caller bounds the range, so this is never an unbounded loop on chain.
  const claimRewardsRange = (poolId: Hex, fromEpoch: bigint, toEpoch: bigint) =>
    writeContractAsync({
      address: addresses.launchHook,
      abi: launchHookAbi,
      functionName: "claimRewardsRange",
      args: [poolId, fromEpoch, toEpoch],
    });

  const claimCreatorFee = (poolId: Hex) =>
    writeContractAsync({
      address: addresses.launchHook,
      abi: launchHookAbi,
      functionName: "claimCreatorFee",
      args: [poolId],
    });

  return { claimRewards, claimRewardsRange, claimCreatorFee, isPending };
}
