# LaunchHook indexer (read API)

This is a thin description of the read API the client consumes. There is no separate indexer
service: the subgraph in `../subgraph` IS the indexer, and the client queries its GraphQL
endpoint directly (`VITE_SUBGRAPH_URL`). This file documents the queries the UI depends on so
the two stay in sync. Testnet only.

## Why the subgraph is the read API

The client reads all history and aggregates from the subgraph (one round trip) and reads only
live "claimable now" values straight from the hook contract. This keeps the UI fast and the
on-chain calls minimal. If a dedicated caching/websocket layer is needed later (live trade
feed, push updates), it wraps this same subgraph; it does not replace it.

## Queries the UI depends on

The exact query documents live in `../../client/src/lib/subgraph.ts`. Summary:

### 1. Launch feed (Explore page)
```graphql
query Launches($first: Int = 50) {
  launches(first: $first, orderBy: createdAt, orderDirection: desc) {
    id poolId token name symbol creator phase
    graduationTarget quoteRaised creatorAllocationBps tradeFeeBps
    snipeWindow snipeStartBps launchBlock createdAt graduatedAt
    polQuoteSeeded totalVolume totalFees tradeCount
  }
}
```

### 2. Launch detail + trade history (Trade page)
```graphql
query LaunchDetail($poolId: ID!) {
  launch(id: $poolId) {
    id poolId token name symbol creator phase
    graduationTarget quoteRaised creatorAllocationBps tradeFeeBps
    snipeWindow snipeStartBps launchBlock createdAt graduatedAt
    polQuoteSeeded polTokensSeeded mintRenounced
    totalVolume totalFees feeToTreasury feeToCreator feeToRewards feeToSink tradeCount
  }
  trades(first: 200, orderBy: timestamp, orderDirection: asc, where: { launch: $poolId }) {
    id isBuy trader quoteAmount tokenAmount priceQuotePerToken feePaid snipeTaxToPol
    timestamp blockNumber
  }
}
```

### 3. User position (Rewards page context)
```graphql
query UserPosition($poolId: ID!, $user: Bytes!) {
  rewardClaims(where: { launch: $poolId, participant: $user }) { id amount timestamp }
  creatorClaims(where: { launch: $poolId, creator: $user }) { id amount timestamp }
  activities(first: 100, orderBy: timestamp, orderDirection: desc, where: { launch: $poolId, actor: $user }) {
    id kind scoreDelta timestamp
  }
}
```

## Live contract reads (NOT from the subgraph)

These read the current claimable balance directly from the hook, because a claim can happen
between subgraph blocks and the UI must show the exact pullable amount before the user signs:

- `claimableRewards(poolId, who) -> uint256`
- `claimableCreatorFee(poolId) -> uint256`
- `progressOf(poolId) -> (quoteRaised, graduationTarget)` (fallback if the subgraph lags)
- `phaseOf(poolId) -> uint8`

## Open dependencies (mirror the subgraph README)

- Token `name`/`symbol` (needs a Token template or event fields).
- Per-swap `Trade` event (or swap amounts on `FeeSplit`) to populate `trades` and `totalVolume`.
- Curve/anti-sniper config on the launch (event fields or a view read).
