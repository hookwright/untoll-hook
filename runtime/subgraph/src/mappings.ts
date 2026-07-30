/*
 * LaunchHook subgraph mappings (AssemblyScript, The Graph).
 * One handler per event in contracts/src/interfaces/Events.sol. Keeps the Launch aggregate
 * and the Protocol singleton current so the UI reads history/aggregates in one query.
 * Testnet only. Pre-deployment: `graph codegen` has not been run yet
 * (no network to install @graphprotocol/graph-cli), so the generated types are not present.
 * The handlers target the documented graph-ts + generated-binding APIs.
 */

import { BigInt, BigDecimal, Bytes, ethereum } from "@graphprotocol/graph-ts";
import {
  LaunchInitialized as LaunchInitializedEvent,
} from "../generated/TokenFactory/TokenFactory";
import {
  Graduated as GraduatedEvent,
  FeeSplit as FeeSplitEvent,
  CreatorFeeClaimed as CreatorFeeClaimedEvent,
  RewardsClaimed as RewardsClaimedEvent,
  TreasurySwept as TreasurySweptEvent,
  SnipeTaxToPOL as SnipeTaxToPOLEvent,
  ActivityMetered as ActivityMeteredEvent,
  ReferrerBound as ReferrerBoundEvent,
  LaunchHook,
} from "../generated/LaunchHook/LaunchHook";
import {
  Launch,
  Graduation,
  FeeSplit,
  RewardClaim,
  CreatorClaim,
  TreasurySweep,
  Activity,
  Referral,
  Participant,
  Protocol,
} from "../generated/schema";

const PROTOCOL_ID = "protocol";
const ZERO = BigInt.fromI32(0);

// --- helpers ---

function eventKey(event: ethereum.Event): string {
  return event.transaction.hash.toHex() + "-" + event.logIndex.toString();
}

function poolKey(poolId: Bytes): string {
  return poolId.toHex();
}

function getProtocol(): Protocol {
  let p = Protocol.load(PROTOCOL_ID);
  if (p == null) {
    p = new Protocol(PROTOCOL_ID);
    p.launchCount = 0;
    p.graduatedCount = 0;
    p.totalVolume = ZERO;
    p.totalFees = ZERO;
    p.totalPolSeeded = ZERO;
  }
  return p as Protocol;
}

function participantId(poolId: Bytes, addr: Bytes): string {
  return poolId.toHex() + "-" + addr.toHex();
}

function getParticipant(poolId: Bytes, addr: Bytes, ts: BigInt): Participant {
  let id = participantId(poolId, addr);
  let p = Participant.load(id);
  if (p == null) {
    p = new Participant(id);
    p.launch = poolKey(poolId);
    p.address = addr;
    p.totalScore = ZERO;
    p.totalClaimed = ZERO;
  }
  p.lastActiveAt = ts;
  return p as Participant;
}

// --- factory: launch creation ---

export function handleLaunchInitialized(event: LaunchInitializedEvent): void {
  let id = poolKey(event.params.poolId);
  let l = new Launch(id);
  l.poolId = event.params.poolId;
  l.token = event.params.token;
  l.creator = event.params.creator;
  // name/symbol are read from the token contract at index time; the exact accessor lands
  // with the compiled ABI. Until then, placeholders keyed to the address (see handoff note).
  l.name = "Launch " + id.slice(0, 10);
  l.symbol = "TOKEN";
  l.phase = 0; // Bonding
  l.graduationTarget = event.params.graduationTarget;
  l.quoteRaised = ZERO;
  l.creatorAllocationBps = event.params.creatorAllocationBps;

  // Curve/anti-sniper config is snapshotted in LaunchParams on-chain. It is not carried in
  // the LaunchInitialized event, so it is read from the hook view (registerLaunch params) or
  // added to the event. Defaults here until that is wired (flagged in the indexer README).
  l.tradeFeeBps = 0;
  l.snipeWindow = ZERO;
  l.snipeStartBps = 0;
  l.perWalletCapBps = 0;

  l.graduatedAt = null;
  l.polQuoteSeeded = null;
  l.polTokensSeeded = null;
  l.mintRenounced = false;

  l.totalFees = ZERO;
  l.feeToTreasury = ZERO;
  l.feeToCreator = ZERO;
  l.feeToRewards = ZERO;
  l.feeToSink = ZERO;
  l.totalVolume = ZERO;
  l.tradeCount = 0;

  l.launchBlock = event.block.number;
  l.createdAt = event.block.timestamp;
  l.save();

  let p = getProtocol();
  p.launchCount = p.launchCount + 1;
  p.save();
}

// --- graduation ---

export function handleGraduated(event: GraduatedEvent): void {
  let id = poolKey(event.params.poolId);
  let l = Launch.load(id);
  if (l == null) return;

  l.phase = 2; // Graduated
  l.graduatedAt = event.block.timestamp;
  l.polQuoteSeeded = event.params.quoteSeeded;
  l.polTokensSeeded = event.params.tokensSeeded;
  l.mintRenounced = true; // renounced inside the atomic flip (spec 1.5)
  l.save();

  let g = new Graduation(id);
  g.launch = id;
  g.quoteSeeded = event.params.quoteSeeded;
  g.tokensSeeded = event.params.tokensSeeded;
  g.blockNumber = event.block.number;
  g.timestamp = event.block.timestamp;
  g.save();

  let p = getProtocol();
  p.graduatedCount = p.graduatedCount + 1;
  p.totalPolSeeded = p.totalPolSeeded.plus(event.params.quoteSeeded);
  p.save();
}

// --- fee split (bonding AND post-graduation, same schema) ---

export function handleFeeSplit(event: FeeSplitEvent): void {
  let id = poolKey(event.params.poolId);
  let l = Launch.load(id);
  if (l == null) return;

  let fs = new FeeSplit(eventKey(event));
  fs.launch = id;
  fs.fee = event.params.fee;
  fs.toTreasury = event.params.toTreasury;
  fs.toCreator = event.params.toCreator;
  fs.toRewards = event.params.toRewards;
  fs.toSink = event.params.toSink;
  fs.blockNumber = event.block.number;
  fs.timestamp = event.block.timestamp;
  fs.save();

  l.totalFees = l.totalFees.plus(event.params.fee);
  l.feeToTreasury = l.feeToTreasury.plus(event.params.toTreasury);
  l.feeToCreator = l.feeToCreator.plus(event.params.toCreator);
  l.feeToRewards = l.feeToRewards.plus(event.params.toRewards);
  l.feeToSink = l.feeToSink.plus(event.params.toSink);

  // Approximate quote volume from the fee: a FeeSplit fires once per trade, so counting it
  // gives a trade count; true volume needs the swap amount (see the Trade seam note). We
  // also refresh quoteRaised from the hook view during bonding so the progress bar is exact.
  l.tradeCount = l.tradeCount + 1;
  if (l.phase == 0) {
    let hook = LaunchHook.bind(event.address);
    let progress = hook.try_progressOf(event.params.poolId);
    if (!progress.reverted) {
      l.quoteRaised = progress.value.value0;
    }
  }
  l.save();

  let p = getProtocol();
  p.totalFees = p.totalFees.plus(event.params.fee);
  p.save();
}

// --- pull-based claims ---

export function handleCreatorFeeClaimed(event: CreatorFeeClaimedEvent): void {
  let id = poolKey(event.params.poolId);
  if (Launch.load(id) == null) return;

  let c = new CreatorClaim(eventKey(event));
  c.launch = id;
  c.creator = event.params.creator;
  c.amount = event.params.amount;
  c.blockNumber = event.block.number;
  c.timestamp = event.block.timestamp;
  c.save();
}

export function handleRewardsClaimed(event: RewardsClaimedEvent): void {
  let id = poolKey(event.params.poolId);
  if (Launch.load(id) == null) return;

  let r = new RewardClaim(eventKey(event));
  r.launch = id;
  r.participant = event.params.participant;
  r.amount = event.params.amount;
  r.blockNumber = event.block.number;
  r.timestamp = event.block.timestamp;
  r.save();

  let part = getParticipant(event.params.poolId, event.params.participant, event.block.timestamp);
  part.totalClaimed = part.totalClaimed.plus(event.params.amount);
  part.save();
}

export function handleTreasurySwept(event: TreasurySweptEvent): void {
  let id = poolKey(event.params.poolId);
  if (Launch.load(id) == null) return;

  let s = new TreasurySweep(eventKey(event));
  s.launch = id;
  s.treasury = event.params.treasury;
  s.amount = event.params.amount;
  s.blockNumber = event.block.number;
  s.timestamp = event.block.timestamp;
  s.save();
}

// --- anti-sniper ---

export function handleSnipeTaxToPOL(event: SnipeTaxToPOLEvent): void {
  let id = poolKey(event.params.poolId);
  let l = Launch.load(id);
  if (l == null) return;
  // The snipe tax deepens POL; track it on the protocol POL total too.
  let p = getProtocol();
  p.totalPolSeeded = p.totalPolSeeded.plus(event.params.tax);
  p.save();
}

// --- participation / referral ---

export function handleActivityMetered(event: ActivityMeteredEvent): void {
  let id = poolKey(event.params.poolId);
  if (Launch.load(id) == null) return;

  let a = new Activity(eventKey(event));
  a.launch = id;
  a.actor = event.params.actor;
  a.kind = event.params.kind;
  a.scoreDelta = event.params.scoreDelta;
  a.blockNumber = event.block.number;
  a.timestamp = event.block.timestamp;
  a.save();

  let part = getParticipant(event.params.poolId, event.params.actor, event.block.timestamp);
  part.totalScore = part.totalScore.plus(event.params.scoreDelta);
  part.save();
}

export function handleReferrerBound(event: ReferrerBoundEvent): void {
  let id = event.params.referred.toHex();
  let r = new Referral(id);
  r.referred = event.params.referred;
  r.referrer = event.params.referrer;
  r.blockNumber = event.block.number;
  r.timestamp = event.block.timestamp;
  r.save();
}
