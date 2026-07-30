# LaunchHook client

One-click launch/trade UI for LaunchHook. Vite + React + TypeScript, wagmi/viem + RainbowKit,
reading history/aggregates from The Graph subgraph in `../runtime/subgraph`.

> **Status: pre-deployment.** This is the real client, not a mock, but it has not yet been run
> against a live deployment (the contracts are testnet-bound). Install and run it with the
> commands below.

## Install and run

```bash
cd client
npm install          # install dependencies
cp .env.example .env.local   # then fill the VITE_* values from your deploy
npm run dev          # Vite dev server on http://localhost:5173
npm run typecheck    # tsc, no emit
npm run build        # tsc -b && vite build -> dist/
npm run preview      # serve the production build
```

## Environment

All config is env-driven so the same client targets Robinhood Chain testnet or Base Sepolia by
changing `.env.local` only. See `.env.example`. The three addresses (`VITE_LAUNCH_HOOK`,
`VITE_TOKEN_FACTORY`, `VITE_SUBGRAPH_URL`) and the chain id/rpc are filled after the testnet deploy.

## Screens

- **Explore** (`/`) - the launch feed. Each card shows name, phase, progress-to-graduation, volume,
  creator. Reads `launches` from the subgraph.
- **Launch** (`/launch`) - one-click create: name, symbol, graduation target, plus optional advanced
  curve/anti-sniper/fee-split params (PROPOSED defaults, clearly labelled not-locked). Shows the
  creation fee before signing. Calls `TokenFactory.launch`.
- **Trade** (`/t/:poolId`) - the core screen: live bonding-curve chart (hand-rolled SVG, no chart
  dependency), buy/sell panel, the anti-sniper window state, the progress-to-graduation bar, the
  three-state phase strip (Bonding / Graduating / Graduated), on-chain safety facts, and the
  transparent four-bucket fee split.
- **Rewards** (`/rewards`) - the user's claimable ACTIVE participation rewards and the creator's
  claimable cut, both pull-based claim buttons (`claimRewards` / `claimCreatorFee`).

## Architecture

- **Reads:** history + aggregates come from the subgraph (`src/lib/subgraph.ts`, `src/hooks/useLaunches.ts`);
  only live "claimable now" values come straight from the hook contract (`src/hooks/useRewards.ts`).
  This keeps the page fast and the on-chain calls minimal.
- **Writes:** launch (`useLaunchToken`), and the two pull-based claims (`useRewards`). The user signs
  their own transactions; the app is non-custodial and never holds keys or funds.
- **Design language:** CSS custom properties in `src/styles/tokens.css` (dark-first trading surface,
  single teal accent, semantic phase colors), composed through the primitives in
  `src/components/ui/`. Not a wireframe: a real, consistent component set.

## Copy / brand rails enforced (compliance by construction)

- No "Robinhood" / homophone in any copy, class name, or asset. No implied affiliation or endorsement.
- Rewards are described only as earnings from ACTIVE on-chain participation. Bucket 4 is
  "supply policy", never "buyback-for-price".
- a persistent testnet banner; no "reviewed" or "live on mainnet" badge;
  facts that only become true at graduation render as pending, not achieved.
- Non-custodial framing throughout: the UI never asks the user to trust an admin with funds.

## Contract details the UI still needs (pending the contract wiring)

These are flagged in code and gate the two remaining live actions. Nothing is faked as working.

1. **The curve swap-router entry.** Bonding buy/sell routes through the v4 swap path, but the exact
   router/entry-point the client should call for a curve buy/sell (and its args) is not in the
   drafted interfaces (`ILaunchHook.sol` has no swap entry; `docs/ARCHITECTURE.md` §7 lists swap
   plumbing as a provisional seam). `TradePanel` computes the intent and fee now and gates the send
   behind an honest notice until this lands. Needed: the router address + ABI + the exact buy/sell
   call shape (PoolKey, amount, min-out, recipient).
2. **`TokenFactory.launch` ABI.** The factory function signature is not in a published interface
   file. `src/config/contracts.ts` carries the UI's PROPOSED binding derived from
   `ILaunchHook.LaunchParams` + `docs/ARCHITECTURE.md`; confirm/replace it with the compiled artifact.
3. **`creationFee` accessor.** The UI reads the creation fee from the factory (`creationFee()` view).
   Confirm the factory exposes it (or how the fee is otherwise read) so the fee is shown before signing.
4. **Live per-block anti-sniper fee.** `_currentFeeBps(poolId)` (docs §6) is an review-critical function;
   exposing it as a view would let `AntiSniperNotice` show the exact current-block fee instead of the
   configured start/end.
5. **Curve shape for the chart.** `CurveChart` plots a display approximation; the exact curve formula
   from `contracts/src/curve/BondingCurve.sol` (or a `quote(poolId, amountIn)` view) would let the
   plotted line and buy/sell previews match on-chain pricing.

Once the ABIs are compiled (`forge build` in `../contracts`), regenerate `src/config/contracts.ts`
from the artifacts rather than maintaining the hand-derived ABIs.
