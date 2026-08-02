import { useWriteContract, useReadContract, useAccount } from "wagmi";
import { addresses, tokenFactoryAbi } from "@/config/contracts";
import { parseEther, zeroAddress, type Address } from "viem";

/*
 * Launch (create) hook. One-click create: name/symbol/curve params -> TokenFactory.launch.
 * The creation fee is read live from the factory so the UI shows the real cost before the
 * user signs (Don't Make Me Think: never surprise the user with a fee at signing time).
 * Non-custodial: the user signs their own creation tx; the factory is the sole registrar.
 */

export interface LaunchForm {
  name: string;
  symbol: string;
  graduationTargetEth: string; // human ETH string
  tradeFeeBps: number;
  snipeWindowBlocks: number;
  snipeStartBps: number;
  perWalletCapBps: number;
  creatorAllocationBps: number; // disclosed pre-mint, default 0
  bucketBps: [number, number, number, number]; // ops/creator/participation/buyback, sum 10000
}

/*
 * The quote side of the pair. v4 represents native ETH as the zero address, and the factory
 * sorts the currencies itself, so the form does not have to know which side it lands on.
 */
export const NATIVE_QUOTE = zeroAddress;

export function useCreationFee() {
  return useReadContract({
    address: addresses.tokenFactory,
    abi: tokenFactoryAbi,
    functionName: "creationFee",
    query: { enabled: Boolean(addresses.tokenFactory) },
  });
}

export function useLaunchToken() {
  const { address } = useAccount();
  const { writeContractAsync, isPending, data: txHash } = useWriteContract();

  const launch = async (
    form: LaunchForm,
    creationFeeWei: bigint,
    quoteCurrency: Address = NATIVE_QUOTE,
  ) => {
    if (!address) throw new Error("Connect a wallet first.");
    const params = {
      creator: address as Address,
      graduationTarget: parseEther(form.graduationTargetEth || "0"),
      curveSupply: 0n, // 0 = factory default curve supply; a curve-supply input can be added
      snipeWindow: BigInt(form.snipeWindowBlocks),
      tradeFeeBps: form.tradeFeeBps,
      snipeStartBps: form.snipeStartBps,
      perWalletCapBps: form.perWalletCapBps,
      creatorAllocationBps: form.creatorAllocationBps,
      bucketBps: form.bucketBps,
    } as const;

    return writeContractAsync({
      address: addresses.tokenFactory,
      abi: tokenFactoryAbi,
      functionName: "launch",
      args: [quoteCurrency, form.name, form.symbol, params],
      value: creationFeeWei,
    });
  };

  return { launch, isPending, txHash };
}
