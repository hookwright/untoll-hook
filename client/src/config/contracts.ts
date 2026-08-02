import type { Address } from "viem";

/*
 * Generated file. Regenerate it rather than patching it by hand.
 *
 * Addresses come from the chain 46630 deploy record, read back with eth_getCode after
 * broadcast and source-verified on Blockscout. Every one can be overridden by a Vite env var
 * so a local fork or a later redeploy needs no code change.
 *
 * ABIs are derived from the Solidity declarations in contracts/src at dcd7001, not
 * from a compiled artifact. Consequence worth knowing before you rely on this file: custom
 * error selectors and the surface LaunchHook inherits from BaseCustomCurve are not in here.
 * Add the compiled ABI when you need to decode a revert reason.
 *
 * PoolId encodes as bytes32 and Currency as address (both are v4-core value types).
 */

export const CHAIN_ID = 46630;

export const addresses = {
  poolManager: (import.meta.env.VITE_POOL_MANAGER ?? "0x8366a39CC670B4001A1121B8F6A443A643e40951") as Address,
  launchHook: (import.meta.env.VITE_LAUNCH_HOOK ?? "0x6793347aE686A80c65BA49204Fe33b5C8bbB6aC8") as Address,
  tokenFactory: (import.meta.env.VITE_TOKEN_FACTORY ?? "0x325407204587605AE974a82406F70dD7A1E5A961") as Address,
  launchTokenImplementation: (import.meta.env.VITE_LAUNCH_TOKEN_IMPL ??
    "0xEdD7231CF1e60974a204CD8421E4C116a4955320") as Address,
  reputationRegistry: (import.meta.env.VITE_REPUTATION_REGISTRY ??
    "0x0f25a173B280b65326f5fB7ACa85EA45D4B9Ea37") as Address,
  polMath: (import.meta.env.VITE_POL_MATH ?? "0x3bc569e059c359a430722f4adaaf37bd64915037") as Address,
};

// The two immutables welded into LaunchHook at construction. Read-only here; the UI shows
// them so anyone can check the treasury and the pause guardian are separate wallets.
export const immutables = {
  treasury: "0x0cd6724019EFBA2ff175fA05a74E43eb0f4aa847" as Address,
  pauseGuardian: "0x636ba41419248456F4c02EB8825e6835eb0d9524" as Address,
};

// Phase, mirrors ILaunchHook.Phase.
export enum Phase {
  Bonding = 0,
  Graduating = 1,
  Graduated = 2,
}

// ActivityKind, mirrors ILaunchHook.ActivityKind.
export enum ActivityKind {
  Launch = 0,
  Trade = 1,
  LP = 2,
  Refer = 3,
}

// TokenFactory: one-call launch, plus the deterministic-address preflight the create form uses.
export const tokenFactoryAbi = [
  {
    type: "function",
    name: "launch",
    stateMutability: "payable",
    inputs: [
      {
        name: "quoteCurrency",
        type: "address",
      },
      {
        name: "name",
        type: "string",
      },
      {
        name: "symbol",
        type: "string",
      },
      {
        name: "params",
        type: "tuple",
        components: [
          {
            name: "creator",
            type: "address",
          },
          {
            name: "graduationTarget",
            type: "uint96",
          },
          {
            name: "curveSupply",
            type: "uint128",
          },
          {
            name: "snipeWindow",
            type: "uint64",
          },
          {
            name: "tradeFeeBps",
            type: "uint16",
          },
          {
            name: "snipeStartBps",
            type: "uint16",
          },
          {
            name: "perWalletCapBps",
            type: "uint16",
          },
          {
            name: "creatorAllocationBps",
            type: "uint16",
          },
          {
            name: "bucketBps",
            type: "uint16[4]",
          },
        ],
      },
    ],
    outputs: [
      {
        name: "token",
        type: "address",
      },
      {
        name: "poolId",
        type: "bytes32",
      },
    ],
  },
  {
    type: "function",
    name: "predictToken",
    stateMutability: "view",
    inputs: [
      {
        name: "creator",
        type: "address",
      },
      {
        name: "name",
        type: "string",
      },
      {
        name: "symbol",
        type: "string",
      },
    ],
    outputs: [
      {
        name: "",
        type: "address",
      },
    ],
  },
  {
    type: "function",
    name: "bindReferrer",
    stateMutability: "nonpayable",
    inputs: [
      {
        name: "referrer",
        type: "address",
      },
    ],
    outputs: [],
  },
  {
    type: "function",
    name: "poolManager",
    stateMutability: "view",
    inputs: [],
    outputs: [
      {
        name: "",
        type: "address",
      },
    ],
  },
  {
    type: "function",
    name: "hook",
    stateMutability: "view",
    inputs: [],
    outputs: [
      {
        name: "",
        type: "address",
      },
    ],
  },
  {
    type: "function",
    name: "tokenImplementation",
    stateMutability: "view",
    inputs: [],
    outputs: [
      {
        name: "",
        type: "address",
      },
    ],
  },
  {
    type: "function",
    name: "creationFee",
    stateMutability: "view",
    inputs: [],
    outputs: [
      {
        name: "",
        type: "uint256",
      },
    ],
  },
  {
    type: "function",
    name: "treasury",
    stateMutability: "view",
    inputs: [],
    outputs: [
      {
        name: "",
        type: "address",
      },
    ],
  },
  {
    type: "function",
    name: "registry",
    stateMutability: "view",
    inputs: [],
    outputs: [
      {
        name: "",
        type: "address",
      },
    ],
  },
] as const;

// LaunchHook: views, the pull-based claims, the pause surface, and the events it emits.
export const launchHookAbi = [
  {
    type: "function",
    name: "phaseOf",
    stateMutability: "view",
    inputs: [
      {
        name: "poolId",
        type: "bytes32",
      },
    ],
    outputs: [
      {
        name: "",
        type: "uint8",
      },
    ],
  },
  {
    type: "function",
    name: "progressOf",
    stateMutability: "view",
    inputs: [
      {
        name: "poolId",
        type: "bytes32",
      },
    ],
    outputs: [
      {
        name: "quoteRaised",
        type: "uint256",
      },
      {
        name: "graduationTarget",
        type: "uint256",
      },
    ],
  },
  {
    type: "function",
    name: "creatorOf",
    stateMutability: "view",
    inputs: [
      {
        name: "poolId",
        type: "bytes32",
      },
    ],
    outputs: [
      {
        name: "",
        type: "address",
      },
    ],
  },
  {
    type: "function",
    name: "claimableCreatorFee",
    stateMutability: "view",
    inputs: [
      {
        name: "poolId",
        type: "bytes32",
      },
    ],
    outputs: [
      {
        name: "",
        type: "uint256",
      },
    ],
  },
  {
    type: "function",
    name: "claimableRewards",
    stateMutability: "view",
    inputs: [
      {
        name: "poolId",
        type: "bytes32",
      },
      {
        name: "who",
        type: "address",
      },
      {
        name: "epochIndex",
        type: "uint256",
      },
    ],
    outputs: [
      {
        name: "",
        type: "uint256",
      },
    ],
  },
  {
    type: "function",
    name: "currentEpoch",
    stateMutability: "view",
    inputs: [
      {
        name: "poolId",
        type: "bytes32",
      },
    ],
    outputs: [
      {
        name: "",
        type: "uint256",
      },
    ],
  },
  {
    type: "function",
    name: "claimCreatorFee",
    stateMutability: "nonpayable",
    inputs: [
      {
        name: "poolId",
        type: "bytes32",
      },
    ],
    outputs: [],
  },
  {
    type: "function",
    name: "claimRewards",
    stateMutability: "nonpayable",
    inputs: [
      {
        name: "poolId",
        type: "bytes32",
      },
      {
        name: "epochIndex",
        type: "uint256",
      },
    ],
    outputs: [],
  },
  {
    type: "function",
    name: "claimRewardsRange",
    stateMutability: "nonpayable",
    inputs: [
      {
        name: "poolId",
        type: "bytes32",
      },
      {
        name: "fromEpoch",
        type: "uint256",
      },
      {
        name: "toEpoch",
        type: "uint256",
      },
    ],
    outputs: [],
  },
  {
    type: "function",
    name: "sweepTreasury",
    stateMutability: "nonpayable",
    inputs: [
      {
        name: "poolId",
        type: "bytes32",
      },
    ],
    outputs: [],
  },
  {
    type: "function",
    name: "pauseNewLaunches",
    stateMutability: "nonpayable",
    inputs: [
      {
        name: "duration",
        type: "uint64",
      },
    ],
    outputs: [],
  },
  {
    type: "function",
    name: "unpauseNewLaunches",
    stateMutability: "nonpayable",
    inputs: [],
    outputs: [],
  },
  {
    type: "function",
    name: "factory",
    stateMutability: "view",
    inputs: [],
    outputs: [
      {
        name: "",
        type: "address",
      },
    ],
  },
  {
    type: "function",
    name: "treasury",
    stateMutability: "view",
    inputs: [],
    outputs: [
      {
        name: "",
        type: "address",
      },
    ],
  },
  {
    type: "function",
    name: "pauseGuardian",
    stateMutability: "view",
    inputs: [],
    outputs: [
      {
        name: "",
        type: "address",
      },
    ],
  },
  {
    type: "function",
    name: "pauseExpiry",
    stateMutability: "view",
    inputs: [],
    outputs: [
      {
        name: "",
        type: "uint64",
      },
    ],
  },
  {
    type: "event",
    name: "LaunchInitialized",
    anonymous: false,
    inputs: [
      {
        name: "poolId",
        type: "bytes32",
        indexed: true,
      },
      {
        name: "token",
        type: "address",
        indexed: true,
      },
      {
        name: "creator",
        type: "address",
        indexed: true,
      },
      {
        name: "graduationTarget",
        type: "uint96",
        indexed: false,
      },
      {
        name: "creatorAllocationBps",
        type: "uint16",
        indexed: false,
      },
    ],
  },
  {
    type: "event",
    name: "Graduated",
    anonymous: false,
    inputs: [
      {
        name: "poolId",
        type: "bytes32",
        indexed: true,
      },
      {
        name: "quoteSeeded",
        type: "uint256",
        indexed: false,
      },
      {
        name: "tokensSeeded",
        type: "uint256",
        indexed: false,
      },
    ],
  },
  {
    type: "event",
    name: "FeeSplit",
    anonymous: false,
    inputs: [
      {
        name: "poolId",
        type: "bytes32",
        indexed: true,
      },
      {
        name: "fee",
        type: "uint256",
        indexed: false,
      },
      {
        name: "toTreasury",
        type: "uint256",
        indexed: false,
      },
      {
        name: "toCreator",
        type: "uint256",
        indexed: false,
      },
      {
        name: "toRewards",
        type: "uint256",
        indexed: false,
      },
      {
        name: "toSink",
        type: "uint256",
        indexed: false,
      },
    ],
  },
  {
    type: "event",
    name: "CreatorFeeClaimed",
    anonymous: false,
    inputs: [
      {
        name: "poolId",
        type: "bytes32",
        indexed: true,
      },
      {
        name: "creator",
        type: "address",
        indexed: true,
      },
      {
        name: "amount",
        type: "uint256",
        indexed: false,
      },
    ],
  },
  {
    type: "event",
    name: "RewardsClaimed",
    anonymous: false,
    inputs: [
      {
        name: "poolId",
        type: "bytes32",
        indexed: true,
      },
      {
        name: "participant",
        type: "address",
        indexed: true,
      },
      {
        name: "amount",
        type: "uint256",
        indexed: false,
      },
    ],
  },
  {
    type: "event",
    name: "TreasurySwept",
    anonymous: false,
    inputs: [
      {
        name: "poolId",
        type: "bytes32",
        indexed: true,
      },
      {
        name: "treasury",
        type: "address",
        indexed: true,
      },
      {
        name: "amount",
        type: "uint256",
        indexed: false,
      },
    ],
  },
  {
    type: "event",
    name: "SnipeTaxToPOL",
    anonymous: false,
    inputs: [
      {
        name: "poolId",
        type: "bytes32",
        indexed: true,
      },
      {
        name: "buyer",
        type: "address",
        indexed: true,
      },
      {
        name: "tax",
        type: "uint256",
        indexed: false,
      },
    ],
  },
  {
    type: "event",
    name: "ActivityMetered",
    anonymous: false,
    inputs: [
      {
        name: "poolId",
        type: "bytes32",
        indexed: true,
      },
      {
        name: "actor",
        type: "address",
        indexed: true,
      },
      {
        name: "kind",
        type: "uint8",
        indexed: false,
      },
      {
        name: "scoreDelta",
        type: "uint256",
        indexed: false,
      },
    ],
  },
  {
    type: "event",
    name: "OrphanedRewardToReserve",
    anonymous: false,
    inputs: [
      {
        name: "poolId",
        type: "bytes32",
        indexed: true,
      },
      {
        name: "amount",
        type: "uint256",
        indexed: false,
      },
    ],
  },
  {
    type: "event",
    name: "EpochRolled",
    anonymous: false,
    inputs: [
      {
        name: "poolId",
        type: "bytes32",
        indexed: true,
      },
      {
        name: "newEpoch",
        type: "uint256",
        indexed: false,
      },
      {
        name: "windowStart",
        type: "uint64",
        indexed: false,
      },
    ],
  },
  {
    type: "event",
    name: "FactorySet",
    anonymous: false,
    inputs: [
      {
        name: "factory",
        type: "address",
        indexed: true,
      },
    ],
  },
  {
    type: "event",
    name: "NewLaunchesPaused",
    anonymous: false,
    inputs: [
      {
        name: "guardian",
        type: "address",
        indexed: true,
      },
      {
        name: "autoExpiry",
        type: "uint64",
        indexed: false,
      },
    ],
  },
  {
    type: "event",
    name: "NewLaunchesUnpaused",
    anonymous: false,
    inputs: [
      {
        name: "by",
        type: "address",
        indexed: true,
      },
    ],
  },
] as const;

// ReputationRegistry: the durable cross-launch counters. Status only, nothing reads it on a
// fee, trade, or accrual path.
export const reputationRegistryAbi = [
  {
    type: "function",
    name: "factory",
    stateMutability: "view",
    inputs: [],
    outputs: [
      {
        name: "",
        type: "address",
      },
    ],
  },
  {
    type: "function",
    name: "referrerOf",
    stateMutability: "view",
    inputs: [
      {
        name: "",
        type: "address",
      },
    ],
    outputs: [
      {
        name: "",
        type: "address",
      },
    ],
  },
  {
    type: "function",
    name: "launchesCreated",
    stateMutability: "view",
    inputs: [
      {
        name: "",
        type: "address",
      },
    ],
    outputs: [
      {
        name: "",
        type: "uint256",
      },
    ],
  },
  {
    type: "function",
    name: "totalBinds",
    stateMutability: "view",
    inputs: [],
    outputs: [
      {
        name: "",
        type: "uint256",
      },
    ],
  },
  {
    type: "function",
    name: "totalLaunches",
    stateMutability: "view",
    inputs: [],
    outputs: [
      {
        name: "",
        type: "uint256",
      },
    ],
  },
  {
    type: "event",
    name: "ReferrerBound",
    anonymous: false,
    inputs: [
      {
        name: "referred",
        type: "address",
        indexed: true,
      },
      {
        name: "referrer",
        type: "address",
        indexed: true,
      },
    ],
  },
  {
    type: "event",
    name: "LaunchRecorded",
    anonymous: false,
    inputs: [
      {
        name: "creator",
        type: "address",
        indexed: true,
      },
      {
        name: "creatorTotal",
        type: "uint256",
        indexed: false,
      },
      {
        name: "protocolTotal",
        type: "uint256",
        indexed: false,
      },
    ],
  },
] as const;

/*
 * Not in this file, and each one is a real gap rather than an oversight:
 *
 * - The bonding buy/sell entry. The curve IS the pool, so a bonding trade is a v4 swap and
 *   routes through a swap router with the PoolKey, not through a function on the hook. That
 *   router entry is not built, so TradePanel builds the intent and shows it instead of
 *   sending a transaction.
 * - registerLaunch. Factory-only and callable once per pool, so the client never calls it.
 * - ReputationRegistry.bindReferrer and recordLaunch. Both are onlyFactory. Bind a referrer
 *   through TokenFactory.bindReferrer, which is the pass-through the UI is meant to use.
 * - SinkFallback. Declared in the shared event schema and emitted by nothing in src, checked
 *   against the deployed runtime bytecode as well as the sources. A handler bound to it would
 *   never fire, so it is on no ABI here.
 * - ReferrerBound, on the hook. The hook never emits it. ReputationRegistry does, so it is on
 *   that ABI instead, which is where a referral indexer should listen.
 */
