import type { Address } from "viem";

/*
 * Contract addresses + minimal ABIs the UI binds to.
 * ABIs are hand-derived from contracts/src/interfaces/ILaunchHook.sol and Events.sol
 * (interfaces, not a frozen ABI). Regenerate from the compiled artifacts
 * once `forge build` runs. See the handoff notes in client/README.md.
 *
 * These addresses are testnet placeholders, empty until the deploy.
 */

export const addresses = {
  poolManager: (import.meta.env.VITE_POOL_MANAGER ?? "") as Address,
  launchHook: (import.meta.env.VITE_LAUNCH_HOOK ?? "") as Address,
  tokenFactory: (import.meta.env.VITE_TOKEN_FACTORY ?? "") as Address,
};

// Phase enum, mirrors ILaunchHook.Phase.
export enum Phase {
  Bonding = 0,
  Graduating = 1,
  Graduated = 2,
}

// ActivityKind enum, mirrors ILaunchHook.ActivityKind.
export enum ActivityKind {
  Launch = 0,
  Trade = 1,
  LP = 2,
  Refer = 3,
}

/*
 * TokenFactory: one-call launch. The exact tuple shape follows ILaunchHook.LaunchParams
 * and docs/ARCHITECTURE.md (TokenFactory.launch registration atomicity). The factory
 * signature itself is NOT yet in a published interface file, so this is the UI's
 * proposed binding and is flagged as a handoff to the contract author (see README).
 */
export const tokenFactoryAbi = [
  {
    type: "function",
    name: "launch",
    stateMutability: "payable",
    inputs: [
      { name: "name", type: "string" },
      { name: "symbol", type: "string" },
      {
        name: "params",
        type: "tuple",
        components: [
          { name: "creator", type: "address" },
          { name: "graduationTarget", type: "uint96" },
          { name: "curveSupply", type: "uint128" },
          { name: "snipeWindow", type: "uint64" },
          { name: "tradeFeeBps", type: "uint16" },
          { name: "snipeStartBps", type: "uint16" },
          { name: "perWalletCapBps", type: "uint16" },
          { name: "creatorAllocationBps", type: "uint16" },
          { name: "bucketBps", type: "uint16[4]" },
        ],
      },
    ],
    outputs: [
      { name: "token", type: "address" },
      { name: "poolId", type: "bytes32" },
    ],
  },
  {
    type: "function",
    name: "creationFee",
    stateMutability: "view",
    inputs: [],
    outputs: [{ name: "", type: "uint256" }],
  },
] as const;

// LaunchHook views + pull-based claims, mirrors ILaunchHook.
export const launchHookAbi = [
  {
    type: "function",
    name: "phaseOf",
    stateMutability: "view",
    inputs: [{ name: "poolId", type: "bytes32" }],
    outputs: [{ name: "", type: "uint8" }],
  },
  {
    type: "function",
    name: "progressOf",
    stateMutability: "view",
    inputs: [{ name: "poolId", type: "bytes32" }],
    outputs: [
      { name: "quoteRaised", type: "uint256" },
      { name: "graduationTarget", type: "uint256" },
    ],
  },
  {
    type: "function",
    name: "creatorOf",
    stateMutability: "view",
    inputs: [{ name: "poolId", type: "bytes32" }],
    outputs: [{ name: "", type: "address" }],
  },
  {
    type: "function",
    name: "claimableCreatorFee",
    stateMutability: "view",
    inputs: [{ name: "poolId", type: "bytes32" }],
    outputs: [{ name: "", type: "uint256" }],
  },
  {
    type: "function",
    name: "claimableRewards",
    stateMutability: "view",
    inputs: [
      { name: "poolId", type: "bytes32" },
      { name: "who", type: "address" },
    ],
    outputs: [{ name: "", type: "uint256" }],
  },
  {
    type: "function",
    name: "claimCreatorFee",
    stateMutability: "nonpayable",
    inputs: [{ name: "poolId", type: "bytes32" }],
    outputs: [],
  },
  {
    type: "function",
    name: "claimRewards",
    stateMutability: "nonpayable",
    inputs: [{ name: "poolId", type: "bytes32" }],
    outputs: [],
  },
  {
    type: "function",
    name: "sweepTreasury",
    stateMutability: "nonpayable",
    inputs: [{ name: "poolId", type: "bytes32" }],
    outputs: [],
  },
] as const;

/*
 * Trade binding. The bonding-phase buy/sell goes through the v4 swap path (the curve IS
 * the pool), so the real call routes via a v4 universal-router / swap-router with the
 * PoolKey. That router surface is NOT in the drafted interfaces yet: the UI needs the
 * exact swap entry the client should call for a curve buy/sell. Flagged as a handoff
 * (see README "Contract details the UI still needs"). Until then TradePanel builds the
 * intent and shows it, gated behind a "wire me" notice rather than faking a live tx.
 */
