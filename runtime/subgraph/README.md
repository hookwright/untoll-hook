# LaunchHook subgraph

The Graph subgraph that indexes the LaunchHook contracts so the client reads launch history,
progress, fee splits, rewards, and graduation in one query.

> **Status: pre-deployment.** `graph codegen` / `graph build` have not run in this
> environment (no network to install `@graphprotocol/graph-cli`). The mappings target the
> documented graph-ts + generated-binding APIs. Testnet only.

## Build and deploy

```bash
cd runtime/subgraph
npm install                 # install dependencies
# 1. fill abis/*.json from the compiled contract artifacts (forge build in ../../contracts)
# 2. fill address + startBlock in networks.json (or subgraph.yaml) from the testnet deploy
npm run codegen             # generate AssemblyScript types from schema + ABIs
npm run build               # compile the mappings to wasm
npm run deploy              # deploy to your Graph node (uses GRAPH_NODE_URL, SUBGRAPH_DEPLOY_KEY)
```

## Data sources

- **TokenFactory** - `LaunchInitialized` (creates the `Launch` entity).
- **LaunchHook** (singleton) - `Graduated`, `FeeSplit`, `CreatorFeeClaimed`, `RewardsClaimed`,
  `TreasurySwept`, `SnipeTaxToPOL`, `ActivityMetered`, `ReferrerBound`.

Events mirror `contracts/src/interfaces/Events.sol` exactly.

## Entities

`Launch` (aggregate root, id = poolId), `Trade`, `Graduation`, `FeeSplit`, `RewardClaim`,
`CreatorClaim`, `TreasurySweep`, `Activity`, `Referral`, `Participant` (per-user score),
`Protocol` (singleton totals incl. the compounding POL balance-sheet).

## Seams flagged for the contract author (nothing faked)

1. **Token name/symbol.** Not in `LaunchInitialized`. The mapping sets placeholder name/symbol;
   wire a `Token` template data source (read `name()`/`symbol()` from the ERC20) or add them to
   the event. Until then the UI shows the placeholder.
2. **Curve/anti-sniper config.** `tradeFeeBps`, `snipeWindow`, `snipeStartBps`, `perWalletCapBps`
   live in `LaunchParams` (snapshotted on-chain) but are not in `LaunchInitialized`. Either add
   them to the event or read them from a hook view at index time. Defaulted to 0 for now.
3. **Trade rows.** There is no per-swap `Trade`/`Swap` event in `Events.sol` yet (fees emit via
   `FeeSplit`, anti-sniper via `SnipeTaxToPOL`). The `Trade` entity is defined for the chart, but
   the mapping cannot populate `quoteAmount`/`tokenAmount`/`price` without a swap event or the
   swap amounts in `FeeSplit`. Recommended: add a `Trade(poolId, buyer, isBuy, quoteAmount,
   tokenAmount, feePaid)` event, or extend `FeeSplit` with the swap amount. `quoteRaised` is kept
   exact meanwhile by reading `progressOf` in `handleFeeSplit` during bonding.
4. **`totalVolume`.** Same dependency as (3): needs the per-swap quote amount.
