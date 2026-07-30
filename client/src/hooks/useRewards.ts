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

export function useClaimableRewards(poolId: Hex | undefined) {
  const { address } = useAccount();
  return useReadContract({
    address: addresses.launchHook,
    abi: launchHookAbi,
    functionName: "claimableRewards",
    args: poolId && address ? [poolId, address as Address] : undefined,
    query: { enabled: Boolean(poolId && address), refetchInterval: 12_000 },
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

  const claimRewards = (poolId: Hex) =>
    writeContractAsync({
      address: addresses.launchHook,
      abi: launchHookAbi,
      functionName: "claimRewards",
      args: [poolId],
    });

  const claimCreatorFee = (poolId: Hex) =>
    writeContractAsync({
      address: addresses.launchHook,
      abi: launchHookAbi,
      functionName: "claimCreatorFee",
      args: [poolId],
    });

  return { claimRewards, claimCreatorFee, isPending };
}
