import { GraphQLClient } from "graphql-request";

/*
 * Subgraph read client. The UI reads ALL historical + aggregate state (launches,
 * trades, fee splits, reward accrual, graduation) from the subgraph, and reads only
 * live "claimable now" values from the contract directly. This split keeps the UI fast
 * and keeps the on-chain calls to the minimum (Don't Make Me Think: the page should be
 * self-evident and quick; heavy history comes from the indexer, not N contract calls).
 */

const endpoint = import.meta.env.VITE_SUBGRAPH_URL ?? "";

export const gqlClient = new GraphQLClient(endpoint);

// --- query documents (match runtime/subgraph/schema.graphql) ---

export const LAUNCHES_QUERY = /* GraphQL */ `
  query Launches($first: Int = 50, $orderBy: Launch_orderBy = createdAt, $orderDirection: OrderDirection = desc) {
    launches(first: $first, orderBy: $orderBy, orderDirection: $orderDirection) {
      id
      poolId
      token
      name
      symbol
      creator
      phase
      graduationTarget
      quoteRaised
      creatorAllocationBps
      tradeFeeBps
      snipeWindow
      snipeStartBps
      launchBlock
      createdAt
      graduatedAt
      polQuoteSeeded
      totalVolume
      totalFees
      tradeCount
    }
  }
`;

export const LAUNCH_DETAIL_QUERY = /* GraphQL */ `
  query LaunchDetail($poolId: ID!) {
    launch(id: $poolId) {
      id
      poolId
      token
      name
      symbol
      creator
      phase
      graduationTarget
      quoteRaised
      creatorAllocationBps
      tradeFeeBps
      snipeWindow
      snipeStartBps
      launchBlock
      createdAt
      graduatedAt
      polQuoteSeeded
      polTokensSeeded
      mintRenounced
      totalVolume
      totalFees
      feeToTreasury
      feeToCreator
      feeToRewards
      feeToSink
      tradeCount
    }
    trades(
      first: 200
      orderBy: timestamp
      orderDirection: asc
      where: { launch: $poolId }
    ) {
      id
      isBuy
      trader
      quoteAmount
      tokenAmount
      priceQuotePerToken
      feePaid
      snipeTaxToPol
      timestamp
      blockNumber
    }
  }
`;

export const USER_POSITION_QUERY = /* GraphQL */ `
  query UserPosition($poolId: ID!, $user: Bytes!) {
    rewardClaims(where: { launch: $poolId, participant: $user }) {
      id
      amount
      timestamp
    }
    creatorClaims(where: { launch: $poolId, creator: $user }) {
      id
      amount
      timestamp
    }
    activities(
      first: 100
      orderBy: timestamp
      orderDirection: desc
      where: { launch: $poolId, actor: $user }
    ) {
      id
      kind
      scoreDelta
      timestamp
    }
  }
`;

// --- typed shapes returned by the queries above ---

export interface LaunchRow {
  id: string;
  poolId: string;
  token: string;
  name: string;
  symbol: string;
  creator: string;
  phase: number; // 0 Bonding | 1 Graduating | 2 Graduated
  graduationTarget: string;
  quoteRaised: string;
  creatorAllocationBps: number;
  tradeFeeBps: number;
  snipeWindow: string;
  snipeStartBps: number;
  launchBlock: string;
  createdAt: string;
  graduatedAt: string | null;
  polQuoteSeeded: string | null;
  totalVolume: string;
  totalFees: string;
  tradeCount: number;
}

export interface TradeRow {
  id: string;
  isBuy: boolean;
  trader: string;
  quoteAmount: string;
  tokenAmount: string;
  priceQuotePerToken: string;
  feePaid: string;
  snipeTaxToPol: string;
  timestamp: string;
  blockNumber: string;
}
