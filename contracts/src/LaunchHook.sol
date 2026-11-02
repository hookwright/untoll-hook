// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {BaseCustomCurve} from "uniswap-hooks/base/BaseCustomCurve.sol";
import {BaseHook} from "uniswap-hooks/base/BaseHook.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Hooks} from "v4-core/libraries/Hooks.sol";
import {BeforeSwapDelta, toBeforeSwapDelta} from "v4-core/types/BeforeSwapDelta.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "v4-core/types/BalanceDelta.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {SwapMath} from "v4-core/libraries/SwapMath.sol";
import {ProtocolFeeLibrary} from "v4-core/libraries/ProtocolFeeLibrary.sol";
import {StateLibrary} from "v4-core/libraries/StateLibrary.sol";
import {SwapParams, ModifyLiquidityParams} from "v4-core/types/PoolOperation.sol";
import {CurrencySettler} from "uniswap-hooks/utils/CurrencySettler.sol";
import {POLMath} from "./curve/POLMath.sol";

import {FeeRouter} from "./fees/FeeRouter.sol";
import {BondingCurve} from "./curve/BondingCurve.sol";
import {ILaunchHook} from "./interfaces/ILaunchHook.sol";
import {IHookToken} from "./interfaces/IHookToken.sol";
import {LaunchToken} from "./token/LaunchToken.sol";
import {LaunchHookEvents} from "./interfaces/Events.sol";
import {LaunchHookErrors} from "./interfaces/Errors.sol";
import {TransientSlot} from "@openzeppelin/contracts/utils/TransientSlot.sol";

/// @notice The Arbitrum-stack ArbSys precompile. Minimal surface: we only need the L2 block height.
/// @dev Declared here rather than pulled from nitro-contracts to avoid a dependency for one selector.
interface IArbSys {
    /// @return the current L2 block number (NOT the periodically-updated L1 estimate in block.number)
    function arbBlockNumber() external view returns (uint256);
}

/// @title LaunchHook
/// @notice THE hook. One deployment serves unlimited pools; all per-launch state keyed by PoolId
///         (spec 1.1). Extends OZ BaseCustomCurve for the bonding-phase swap-override plumbing
///         (G12: extend, do not re-write); owns only the custom, review-critical slice: the
///         three-state phase machine, the phase-switched beforeSwap, the graduation FLIP, the
///         anti-sniper module, and the always-on post-graduation fee-splitter (via FeeRouter).
/// @dev Two DISTINCT reentrancy guards (spec 1.5 / 1.8):
///        1. the TRANSIENT `insideFlip` all-entry-point guard for the Graduating state, and
///        2. the STEADY-STATE `_splitLock` guard for the post-graduation splitter,
///      because the transient flip and the perpetual splitter have different states and must both
///      be proven (security-review invariants 3 and 16).
contract LaunchHook is BaseCustomCurve, FeeRouter, ILaunchHook {
    using PoolIdLibrary for PoolKey;
    using BondingCurve for BondingCurve.Params;
    using BalanceDeltaLibrary for BalanceDelta;
    using CurrencySettler for Currency;
    using ProtocolFeeLibrary for uint24;
    using ProtocolFeeLibrary for uint16;

    // ----------------------------------------------------------------------------------------
    // Storage (spec 1.3): packed per-launch state. The hot bonding path touches slot 0 + 1.
    // ----------------------------------------------------------------------------------------

    struct Launch {
        // --- hot path ---
        Phase phase; // uint8 under the hood: Bonding / Graduating / Graduated
        uint96 quoteRaised; // quote escrowed so far (the POL seed)
        uint128 tokensSold; // curve cursor (tokens minted along the curve)
        // --- cold params (read-only after init; NO setter, spec 3.1) ---
        uint64 launchBlock; // anti-sniper reference
        uint64 snipeWindow; // N blocks of decaying punitive fee
        uint16 tradeFeeBps; // steady-state fee (PROPOSED 100 = 1.00%, pending sim)
        uint16 snipeStartBps; // punitive fee at block 0
        uint16 perWalletCapBps; // per-wallet buy cap in the window, bps of target
        uint16 creatorAllocationBps; // disclosed pre-mint (default 0)
        uint96 graduationTarget; // quote target that triggers the flip
        uint128 targetCursor; // precomputed cursor at graduation (avoids hot-path recompute)
        // ITEM 3 (operator ruling 2026-07-16): curveSupply is STORED, never derived on read.
        // tokensSold is the curve cursor; curveSupply is the other half of that pair. Deriving it
        // (the previous draft inferred it from targetCursor) re-opens the rounding drift that the
        // conservation invariant exists to close.
        uint128 curveSupply;
        // --- creator + split ---
        address creator; // immutable beneficiary (no redirect, spec 3.1)
        address token; // the LaunchToken clone (sole-minted by this hook)
        // The QUOTE side of the pair, snapshotted at registration. Every bucket in FeeRouter is
        // denominated in this currency, so _payout needs it to know what asset to pay out in.
        // Stored rather than re-derived from a PoolKey because the claim entry points
        // (claimCreatorFee / claimRewards / sweepTreasury) take a PoolId and never see a key, and
        // _beforeInitialize deliberately does not bind a single _poolKey (one hook, many pools).
        address quoteCurrency;
        uint16[4] bucketBps; // immutable-per-launch split (spec 3.1)
        // --- curve math params (immutable) ---
        uint256 basePrice;
        uint256 slope;
    }

    mapping(PoolId => Launch) internal _launch;

    /// @notice Per-launch, per-wallet buy accounting during the snipe window (bonding only, so it
    ///         costs nothing after graduation, spec 1.6). Nested map keyed by PoolId then buyer.
    mapping(PoolId => mapping(address => uint128)) internal _boughtInWindow;

    // NOTE (2026-07-19): `referrerOf` and `bindReferrer` USED TO LIVE HERE. They were extracted to
    // `src/reputation/ReputationRegistry.sol`, whose docstring carries the reasoning. The short
    // version: a reputation graph stored inside the hook cannot outlive the hook, and under the
    // ratified clone-per-launch amendment it could not even survive from one launch to the next.
    // Nothing about a fee path changed with the cut, because the bind never touched one.

    // --- guards ---

    /// @notice The Arbitrum-stack ArbSys precompile address (same on every Arbitrum Orbit chain,
    ///         including Robinhood Chain). Read via _blockNumber(); see the note there for why
    ///         `block.number` is unsafe for the anti-sniper on this chain.
    address internal constant ARB_SYS = address(0x0000000000000000000000000000000000000064);

    /// @notice THE POL CURVE RESERVE. The fraction of `curveSupply` the bonding curve may NOT sell,
    ///         held back as the token side of the protocol-owned liquidity the flip seeds.
    ///
    /// @dev OPERATOR-SIGNED 2026-07-18, LOCKED. Value: 3500 bps (35%).
    ///
    ///      WHY A RESERVE EXISTS AT ALL. `_deriveCurve` used to solve the curve so its integral over
    ///      the WHOLE `curveSupply` equalled `graduationTarget`. That put the graduation cursor at
    ///      `curveSupply`, so a launch that hit its target had sold every token, `tokensForPOL` was 0,
    ///      the full-range liquidity was 0, and a "graduated" pool opened with NO liquidity. The curve
    ///      is now solved over the SELLABLE portion only, so the reserve survives to the flip.
    ///
    ///      WHY 35% AND NOT SOME OTHER NUMBER. At the terminal price the reserved tokens must be worth
    ///      the whole raise for a full-range add to consume both sides. The curve's terminal price is
    ///      k = 19 times the opening price and 1.9x the AVERAGE price paid over the sale, so with a
    ///      reserve fraction R the token side is worth 1.9 * (R / (1 - R)) times the raise, and the
    ///      balance point 1.9R = 1 - R gives
    ///          R = 1 / 2.9 = 34.48%,   general form R = (k + 1) / (3k + 1).
    ///      35% sits just ABOVE that balance point, deliberately.
    ///
    ///      WHY ABOVE AND NOT BELOW (the error is one-sided). BELOW the balance point the TOKEN side
    ///      binds: `getLiquidityForAmounts` takes the min of the two single-sided liquidities, so the
    ///      position cannot consume all the escrowed quote, and the leftover stays as hook-held
    ///      ERC-6909 claims with NO withdrawal path anywhere in this contract, i.e. permanently
    ///      locked. ABOVE the balance point the excess tokens are simply never minted (the token side
    ///      is claims-first, mint-the-shortfall in `_settleTokenSide`), which costs nobody anything.
    ///      So the safe side to land on is at or slightly above R, which is where 3500 sits.
    uint256 internal constant POL_RESERVE_BPS = 3500;

    /// @notice TRANSIENT all-entry-point guard for the Graduating state (spec 1.5, invariant 3).
    ///         True ONLY inside the flip's own POL-seeding call, so beforeAddLiquidity can
    ///         whitelist the flip's own liquidity add while every external LP add/remove reverts.
    ///         Uses transient storage (EIP-1153, cancun) so it auto-clears at tx end.
    bytes32 private constant _INSIDE_FLIP_SLOT = keccak256("untoll.launchhook.transient.insideFlip");

    function _insideFlip() internal view returns (bool) {
        return TransientSlot.tload(TransientSlot.asBoolean(_INSIDE_FLIP_SLOT));
    }

    function _setInsideFlip(bool v) internal {
        TransientSlot.tstore(TransientSlot.asBoolean(_INSIDE_FLIP_SLOT), v);
    }

    /// @notice STEADY-STATE reentrancy guard for the post-graduation splitter (spec 1.8,
    ///         invariant 16). Distinct from _insideFlip because the two states differ.
    bytes32 private constant _SPLIT_LOCK_SLOT = keccak256("untoll.launchhook.transient.splitLock");

    function _splitLock() internal view returns (bool) {
        return TransientSlot.tload(TransientSlot.asBoolean(_SPLIT_LOCK_SLOT));
    }

    function _setSplitLock(bool v) internal {
        TransientSlot.tstore(TransientSlot.asBoolean(_SPLIT_LOCK_SLOT), v);
    }

    /// @notice TRANSIENT carrier for the graduated-swap fee between _beforeSwap (where the fee is
    ///         actually COLLECTED, as ERC-6909 claims, via the beforeSwapReturnDelta) and _afterSwap
    ///         (where it is accrued into the four buckets).
    /// @dev This is what wires the always-on splitter to a real collection mechanism. Carrying the
    ///      collected amount rather than recomputing it in _afterSwap is deliberate: the splitter can
    ///      then NEVER accrue a wei the hook did not actually take (that mismatch is exactly the
    ///      overdraw class of bug, OVERDRAW_FINDING.md). It also makes the graduation-CROSSING swap
    ///      correct for free: that swap enters _beforeSwap in Bonding, so no graduated fee is
    ///      collected, so the slot stays 0 and _afterSwap accrues 0 even though the phase flipped
    ///      mid-callback. Cleared on read.
    bytes32 private constant _GRAD_FEE_SLOT = keccak256("untoll.launchhook.transient.gradFee");

    function _gradFee() internal view returns (uint256) {
        return TransientSlot.tload(TransientSlot.asUint256(_GRAD_FEE_SLOT));
    }

    bytes32 private constant _GRAD_SWAP_SLOT = keccak256("untoll.launchhook.transient.gradSwap");

    function _gradSwap() internal view returns (bool v) {
        bytes32 slot = _GRAD_SWAP_SLOT;
        assembly ("memory-safe") {
            v := tload(slot)
        }
    }

    function _setGradSwap(bool v) internal {
        bytes32 slot = _GRAD_SWAP_SLOT;
        assembly ("memory-safe") {
            tstore(slot, v)
        }
    }

    function _setGradFee(uint256 v) internal {
        TransientSlot.tstore(TransientSlot.asUint256(_GRAD_FEE_SLOT), v);
    }

    /// @dev S3-1: on a buy that CROSSES graduation, the exact quote the AMM leg must take for the
    ///      overflow (stored +1 so zero means "not a crossing swap"). _afterSwap checks the raw AMM
    ///      leg against it and refuses any other fill, so the graduated fee charged before the AMM
    ///      ran is always exactly the rate on what filled. Cleared on read.
    bytes32 private constant _CROSS_SPEC_SLOT = keccak256("untoll.launchhook.transient.crossSpec");

    function _crossSpec() internal view returns (uint256) {
        return TransientSlot.tload(TransientSlot.asUint256(_CROSS_SPEC_SLOT));
    }

    function _setCrossSpec(uint256 v) internal {
        TransientSlot.tstore(TransientSlot.asUint256(_CROSS_SPEC_SLOT), v);
    }

    // --- factory + governance (governable surface is deliberately almost nothing, spec 3.2) ---

    /// @notice The only address allowed to registerLaunch (the TokenFactory). Set once.
    address public factory;

    /// @notice The treasury (bucket-1 recipient; no fund authority over POL/reserves, spec 3.2).
    address public immutable treasury;

    /// @notice The optional platform token read (Model A: a zero IHookToken => "no token", every
    ///         read returns the neutral answer). Model B wires a real HOOK (a config + deploy).
    IHookToken public hookToken;

    /// @notice The deploy owner: the ONLY address that may wire the factory + hookToken once each.
    ///         Not a fund lever (spec 3.2: nothing here touches POL/reserves/reward pool). Set in
    ///         the constructor so there is no land-grab window (M3).
    address public immutable deployOwner;

    // --- pause (pause-NEW-launches only; no fund authority, spec 3.3) ---

    /// @notice The pause multisig. IMMUTABLE, so it is welded into the implementation bytecode and
    ///         every EIP-1167 clone inherits it through delegatecall.
    /// @dev Was plain storage. Under Decision 1 (one hook clone per launch) that was a live hazard:
    ///      clones do NOT run constructors, so `pauseGuardian` was address(0) on every clone and the
    ///      pause power was DEAD on every launch, silently, breaking security-review M4. Making it
    ///      immutable is the same reasoning AMENDED_HANDOFF section 5.5 applies to `treasury`: it is
    ///      a PROTOCOL-level address, not a per-launch parameter, so it belongs in the implementation
    ///      and must never be a launch input (a creator must not be able to nominate their own pause
    ///      guardian, just as they must not point the ops bucket at themselves).
    address public immutable pauseGuardian;

    /// @notice Pause auto-expires (bounded pause, security-review M4). Per-clone storage, which is
    ///         correct: under Decision 1 one hook == one launch, so pausing is per-launch.
    uint64 public pauseExpiry;

    // ========================================================================================
    // LOCKED ECONOMICS (node ruling 2026-10-31 20:30, gate round 1 2026-11-02). Constants, not
    // parameters: no launcher, no owner and no guardian can change a rate or a share.
    // ========================================================================================

    /// @notice Hook fee on every bonding-curve trade: 2.00%.
    uint16 public constant CURVE_FEE_BPS = 200;
    /// @notice Hook fee on every graduated trade (buys and sells, exact-input and exact-output): 1.00%.
    uint16 public constant GRADUATED_FEE_BPS = 100;
    /// @notice The split, same shares on both sides of graduation. Index [0] keeps the rounding dust.
    uint16 public constant PROTOCOL_BPS = 1500; // bucket [0]
    uint16 public constant CREATOR_BPS = 4500; // bucket [1]
    uint16 public constant CREW_BPS = 2500; // bucket [2], the token's own crew
    uint16 public constant BUYBACK_BPS = 1500; // bucket [3], UNTOLL buyback

    // ========================================================================================
    // TVL CAPS on escrowed quote (gate round 1, reworked gate round 3). Settable by the pause
    // guardian, bounded above by hard constants. All cap values are in 18-decimal units: every quote
    // amount is normalised to 18 decimals (amount * 10**(18 - decimals)) before it is compared, so a
    // 6-decimal quote is capped at the same whole-unit number as an 18-decimal one. Normalising
    // DECIMALS is not normalising VALUE: one cap number binds 1 ETH and 1 USDC alike.
    // PROPOSED values; the node has not signed them.
    //
    // Gate round 3 (seat 2 F1, F2, F3), what the guardian lever can and cannot reach:
    //   - poolCap bounds a launch's graduation target AT REGISTRATION. There is no per-buy pool cap:
    //     a pool can never escrow more than its own target, so a per-buy check only ever served to
    //     strand an existing pool below graduation.
    //   - globalCap bounds the normalised sum of bonding escrow across every quote, per buy. Each
    //     pool snapshots the effective global cap at registration and is checked against the
    //     HIGHER of that snapshot and the cap in force now, so lowering the cap binds new launches
    //     only and can never block a buy on an existing pool. A lowered global cap is floored at
    //     the escrow already held.
    //   - every lowered cap expires 7 days after it is set (the pause bound, M4). After expiry a
    //     cap below the default reads as the default; a raised cap stays raised.
    //   - the caps are effective-value VIEWS over storage whose zero value means "default", so an
    //     EIP-1167 clone that never ran the constructor reads the defaults (F2).
    // ========================================================================================

    uint256 public constant MAX_POOL_CAP = 1_000_000 ether;
    uint256 public constant MAX_GLOBAL_CAP = 10_000_000 ether;
    uint256 public constant DEFAULT_POOL_CAP = 100_000 ether;
    uint256 public constant DEFAULT_GLOBAL_CAP = 500_000 ether;
    /// @notice How long a guardian-set cap holds as written: the pause bound (M4).
    uint64 public constant CAP_LOWER_WINDOW = 7 days;

    /// @dev The values the guardian last wrote. Zero (a clone, or never set) reads as the default.
    uint256 internal _poolCapSet;
    uint256 internal _globalCapSet;
    /// @dev S3-2: the PERMANENT values. Only a write at or above the permanent value (a raise)
    ///      moves them; a write below is a lower that binds for CAP_LOWER_WINDOW and then hands
    ///      back to these. Zero reads as the default.
    uint256 internal _poolCapBase;
    uint256 internal _globalCapBase;
    /// @notice The instant the guardian-set caps stop binding below the defaults.
    uint64 public capsExpiry;

    /// @notice Live bonding escrow per quote currency, in that currency's RAW units (quoteRaised
    ///         summed over pools still bonding).
    mapping(address => uint256) public escrowedByQuote;
    /// @notice Live bonding escrow across every quote currency, normalised to 18 decimals. This is
    ///         the number the global cap binds.
    uint256 public escrowedTotal;

    /// @dev Per-pool cap state, one slot: the quote's decimals (read once at registration) and the
    ///      effective global cap the pool registered under.
    struct PoolCapState {
        uint8 quoteDecimals;
        uint248 globalCapAtLaunch;
    }

    mapping(PoolId => PoolCapState) internal _capState;

    // --- crew stream + buyback vault (gate round 1, timelocked gate round 3) ---

    /// @notice The key allowed to sweep a pool's crew bucket. Set first by the protocol (deployOwner),
    ///         rotated afterwards only by the current key.
    mapping(PoolId => address) public crewKeyOf;
    /// @notice S3-4: a rotation proposed by the current key, live only once the new key accepts.
    mapping(PoolId => address) public pendingCrewKeyOf;
    /// @notice Where the buyback bucket is swept. The first set is the deploy wiring and is
    ///         immediate; every later change is queued behind BUYBACK_VAULT_DELAY (seat 2 F4).
    address public buybackVault;
    /// @notice A queued vault change and the earliest instant it can take effect.
    address public pendingBuybackVault;
    uint64 public pendingBuybackVaultEta;
    /// @notice The delay on any buyback vault change after the first: 48 hours.
    uint64 public constant BUYBACK_VAULT_DELAY = 48 hours;

    /// @param _poolManager the v4 PoolManager (chain-agnostic; Robinhood Chain target at deploy)
    /// @param _treasury bucket-1 recipient
    /// @param _pauseGuardian the pause multisig (must be disjoint from treasury/timelock, M4)
    /// @param _deployOwner the address allowed to wire factory + hookToken once each
    ///
    /// @dev WHY `_deployOwner` IS AN EXPLICIT PARAMETER AND NOT `msg.sender` (fixed 2026-07-19).
    ///      It used to read `deployOwner = msg.sender`. That is correct only when the constructor
    ///      runs in a transaction the owner sent DIRECTLY. It does not, and cannot: the permission
    ///      bitmap lives in the low bits of the hook's own address, so the implementation MUST be
    ///      CREATE2-deployed at a mined address, and `script/Deploy.s.sol` does that through the
    ///      canonical Arachnid deterministic-deployment proxy at
    ///      0x4e59b44847b379578588920cA78FbF26c0B4956C. Inside the constructor `msg.sender` is
    ///      therefore the PROXY, never the operator's EOA.
    ///
    ///      `deployOwner` is `immutable` and both `setFactory` and `setHookToken` are gated on it,
    ///      so on a real deploy the factory could never be wired, by anyone, ever. The hook shipped
    ///      as a brick: it deployed, it validated its own permission bits, and it was permanently
    ///      unusable. Measured on a real dry run against chain 46630 (2026-07-19): all three
    ///      contracts deploy in simulation, then `setFactory` reverts NotAuthorizedToUnpause().
    ///
    ///      Routing around CREATE2 is NOT an option: deploy this contract directly and its own
    ///      `_validateHookAddress` reverts, because the address bits no longer encode the
    ///      permissions. The deployer is structurally an intermediary, so ownership has to be
    ///      passed in rather than inferred. Taking it as a parameter also keeps it inside the
    ///      mined initcode hash, so the mined address commits to the owner and a third party
    ///      cannot re-deploy the same bytecode at the same address naming themselves.
    constructor(IPoolManager _poolManager, address _treasury, address _pauseGuardian, address _deployOwner)
        BaseHook(_poolManager)
    {
        if (_treasury == address(0) || _pauseGuardian == address(0) || _deployOwner == address(0)) {
            revert LaunchHookErrors.ZeroAddress();
        }
        treasury = _treasury;
        pauseGuardian = _pauseGuardian;
        deployOwner = _deployOwner; // wires factory + hookToken; no land-grab window (M3)
        // No cap writes here: the caps are views whose unset storage reads as the defaults, so the
        // singleton and every clone (which never runs this constructor) start identical (F2).
    }

    /// @notice Wire a freshly-created CLONE to the factory that created it. Callable exactly once,
    ///         and only while unwired.
    ///
    /// @dev DECISION 1 (one hook clone per launch) requires this. EIP-1167 clones delegatecall an
    ///      immutable implementation and NEVER run its constructor, so:
    ///        - immutables (`poolManager`, `treasury`, `deployOwner`, `pauseGuardian`) survive,
    ///          because they are baked into the implementation's runtime bytecode; but
    ///        - plain STORAGE does not. `factory` was address(0) on every clone, and because
    ///          `registerLaunch` is factory-gated, every clone was unusable. `setFactory` could not
    ///          fix it either: it is gated to `deployOwner`, which on a clone reads the
    ///          IMPLEMENTATION's deployer (an EOA), so TokenFactory could not wire its own clones
    ///          and a human would have had to hand-wire every launch. That is not permissionless.
    ///
    ///      So the factory calls this on the clone it just created, in the same transaction:
    ///          clone = Clones.cloneDeterministic(impl, salt);
    ///          LaunchHook(clone).initialize();
    ///      `factory` becomes msg.sender. There is no front-run window: the clone does not exist
    ///      until the factory CREATE2s it, and the wiring happens atomically in that same call, so
    ///      no third party can interleave a call between creation and initialization.
    ///
    ///      One-way and self-disabling on the implementation: the implementation's own constructor
    ///      leaves `factory` unset, but the implementation is only ever a delegatecall target and is
    ///      never attached to a pool, so initializing it affects no clone (each clone has its own
    ///      storage). Fail-safe default (Anderson): unwired means unusable, never permissive.
    function initialize() external {
        if (factory != address(0)) revert LaunchHookErrors.AlreadyInitialized();
        factory = msg.sender;
        emit LaunchHookEvents.FactorySet(msg.sender);
    }

    /// @notice Wire the factory once (deploy-time bootstrap; not a runtime fund lever).
    /// @dev M3 fix: gated to deployOwner AND one-way, so it cannot be front-run at deploy by an
    ///      attacker setting a factory they control (which is the only address allowed to register).
    function setFactory(address _factory) external {
        if (msg.sender != deployOwner) revert LaunchHookErrors.NotAuthorizedToUnpause(); // owner-only
        if (factory != address(0)) revert LaunchHookErrors.AlreadyInitialized();
        if (_factory == address(0)) revert LaunchHookErrors.ZeroAddress();
        factory = _factory;
    }

    /// @notice Wire the Model B platform token read once (M3). Access-controlled, one-way. Under
    ///         Model A this is never called and every IHookToken read returns the neutral answer.
    /// @dev Not a fund lever: hookToken only supplies the stake multiplier / discount / launch-gate
    ///      reads (spec 3.2). It cannot reach POL, reserves, the reward pool, or the creator accrual.
    function setHookToken(address _hookToken) external {
        if (msg.sender != deployOwner) revert LaunchHookErrors.NotAuthorizedToUnpause(); // owner-only
        if (address(hookToken) != address(0)) revert LaunchHookErrors.AlreadyInitialized();
        if (_hookToken == address(0)) revert LaunchHookErrors.ZeroAddress();
        hookToken = IHookToken(_hookToken);
    }

    // ========================================================================================
    // HOOK PERMISSIONS (spec 1.2): the address IS the capability set (least privilege). We request
    // ONLY the bits we use; deliberately NO beforeDonate/afterDonate and no owner-callable points.
    // ========================================================================================

    /// @notice The permission bitmap encoded into the mined hook address (HookMiner at deploy).
    /// @dev REVIEW-CRITICAL (the permission bitmap is a least-privilege statement). We enable
    ///      beforeInitialize (validate + set Bonding), beforeSwap + beforeSwapReturnDelta (the
    ///      load-bearing curve/anti-sniper/fee path), beforeAddLiquidity + beforeRemoveLiquidity
    ///      (lock external LPing during bonding/flip), and afterSwap (bonding counters; graduated
    ///      splitter). We do NOT request any permission that moves funds outside the two designed
    ///      paths.
    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: true,
            afterInitialize: false,
            beforeAddLiquidity: true,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: true,
            afterRemoveLiquidity: false,
            beforeSwap: true,
            afterSwap: true,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: true,
            afterSwapReturnDelta: true, // graduated sells + exact-output buys pay the fee (gate round 1)
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    // ========================================================================================
    // REGISTRATION (factory-only, once per pool). Snapshots params immutably (spec 3.1).
    // ========================================================================================

    /// @inheritdoc ILaunchHook
    function registerLaunch(PoolKey calldata key, address token, LaunchParams calldata params)
        external
        override
        returns (uint160 terminalSqrtPriceX96)
    {
        if (msg.sender != factory) revert LaunchHookErrors.NotFactory();
        if (pauseExpiry != 0 && block.timestamp < pauseExpiry) revert LaunchHookErrors.NewLaunchesArePaused();

        PoolId poolId = key.toId();
        Launch storage L = _launch[poolId];
        if (L.token != address(0)) revert LaunchHookErrors.LaunchAlreadyExists();

        // Optional creator-reputation gate (Model B; Model A hookToken returns canLaunch == true).
        if (address(hookToken) != address(0) && !hookToken.canLaunch(params.creator)) {
            revert LaunchHookErrors.WrongPhase(); // reuse: not eligible to launch
        }

        // LOCKED ECONOMICS: the split must be exactly the locked split, and the fee field must be 0
        // or exactly the locked curve rate; anything else is refused. Stored values are the constants.
        if (!_isLockedSplit(params.bucketBps)) revert LaunchHookErrors.InvalidBucketSplit();
        if (params.tradeFeeBps != 0 && params.tradeFeeBps != CURVE_FEE_BPS) revert LaunchHookErrors.FeeNotLocked();

        // Snapshot the immutable params. This is the ONLY write of these fields, ever (spec 3.1).
        L.phase = Phase.Bonding;
        L.creator = params.creator;
        L.token = token;
        // The quote side is whichever of the two pool currencies is NOT the launch token. Same
        // orientation rule the swap path and the POL seed use, resolved once here so the claim
        // paths cannot disagree with the accrual paths about what asset a bucket is denominated in.
        L.quoteCurrency =
            Currency.unwrap(key.currency0) == token ? Currency.unwrap(key.currency1) : Currency.unwrap(key.currency0);
        // PER-POOL CAP: a pool can never escrow more than its graduation target, so the target is
        // bounded by poolCap here, in 18-decimal units (F3), and the curve is solved over the
        // bounded target. This is the ONLY place the per-pool cap binds (F1).
        uint8 qDec = _quoteDecimals(L.quoteCurrency);
        uint256 pCap = poolCap() / (10 ** (18 - uint256(qDec))); // the cap in the quote's raw units
        uint96 target = uint256(params.graduationTarget) > pCap ? uint96(pCap) : params.graduationTarget;
        L.graduationTarget = target;
        _capState[poolId] = PoolCapState({quoteDecimals: qDec, globalCapAtLaunch: uint248(globalCap())});
        L.tradeFeeBps = CURVE_FEE_BPS;
        L.snipeWindow = params.snipeWindow;
        L.perWalletCapBps = params.perWalletCapBps;
        L.creatorAllocationBps = params.creatorAllocationBps;
        L.launchBlock = uint64(_blockNumber()); // L2 height, not the L1 estimate (see _blockNumber)
        L.bucketBps = [PROTOCOL_BPS, CREATOR_BPS, CREW_BPS, BUYBACK_BPS];
        // Curve params: provisional mapping from curveSupply + target to a linear curve. The exact
        // basePrice/slope derivation is a tokenomics-architect input (an open decision); here we set
        // placeholders derived so the curve raises `graduationTarget` over `curveSupply` tokens.
        L.curveSupply = params.curveSupply; // ITEM 3: stored, not derived
        (L.basePrice, L.slope) = _deriveCurve(params.curveSupply, target);
        L.targetCursor =
            uint128(BondingCurve.targetCursor(BondingCurve.Params(L.basePrice, L.slope), target));
        // ITEM 5 (operator ruling 2026-07-16): snipeStartBps is DERIVED from k, never an input.
        // MUST run after the curve params exist, since k is a property of the curve.
        // params.snipeStartBps is deliberately IGNORED; see _deriveSnipeStartBps.
        // NOTE: k is measured over the SELLABLE range (the graduation cursor), not over curveSupply.
        // Since the POL curve reserve landed those are different numbers, and the curve the buyer
        // actually trades ends at targetCursor, so that is the terminal price the sniper edge is
        // measured against. Keeps k == 19 and snipeStartBps == 9473 as documented below.
        L.snipeStartBps = uint16(_deriveSnipeStartBps(L.basePrice, L.slope, L.targetCursor));

        // Anchor the bucket-3 accrual epoch's fixed 7-day window at launch time (operator ruling
        // 2026-07-17). Per-pool launch time is an arbitrary phase, which is what decouples the money
        // epoch from the global cosmetic season (THE RUN); the two share no clock. See FeeRouter.
        _epochStart[poolId] = uint64(block.timestamp);

        // Disclosed pre-mint (never silent): mint the creator allocation now, counted in supply.
        if (params.creatorAllocationBps > 0) {
            uint256 alloc = (uint256(params.curveSupply) * params.creatorAllocationBps) / BPS_DENOMINATOR;
            LaunchToken(token).mint(params.creator, alloc);
        }

        emit LaunchHookEvents.LaunchInitialized(
            poolId, token, params.creator, target, params.creatorAllocationBps
        );

        // H2 / invariant 5: hand the factory the price the pool must be INITIALIZED at, which is the
        // curve's TERMINAL marginal price. The bonding phase never trades on the pool's own AMM (the
        // hook consumes every bonding swap in full, so v4 receives amountToSwap == 0 and Pool.swap
        // early-returns without touching slot0), so the pool sits at this price untouched from
        // creation until the flip, and the POL seed lands at exactly the curve terminal price with no
        // price-move machinery inside the flip. This is why registerLaunch must run BEFORE
        // poolManager.initialize (see TokenFactory.launch).
        terminalSqrtPriceX96 = _curveTerminalSqrtPriceX96(L, key);
    }

    // ========================================================================================
    // ABSTRACT-SATISFYING STUBS. BaseCustomCurve declares _getUnspecifiedAmount and
    // _getSwapFeeAmount as abstract. We override _beforeSwap DIRECTLY (below) so these are NEVER
    // reached on our path; they exist only to satisfy the abstract base and are fail-closed. If the
    // audit determines the base's _beforeSwap should be reused instead of fully overridden, the real
    // logic moves here and _beforeSwap delegates to super. Named honestly (decision point).
    // ========================================================================================

    function _getUnspecifiedAmount(SwapParams calldata) internal virtual override returns (uint256) {
        revert LaunchHookErrors.WrongPhase(); // unreachable: _beforeSwap is fully overridden
    }

    function _getSwapFeeAmount(SwapParams calldata, uint256) internal virtual override returns (uint256) {
        revert LaunchHookErrors.WrongPhase(); // unreachable: _beforeSwap is fully overridden
    }

    // ====================================================================================
    // PRODUCT 2: the inherited BaseCustomAccounting LP-SHARE path is permanently DISABLED.
    // External LPs add/remove through the v4 pool directly (allowed post-graduation by our
    // _beforeAddLiquidity override); POL is seeded by _seedPOL via poolManager.modifyLiquidity.
    // The hook never mints or holds LP shares, so these four abstracts fail closed by
    // construction. This is the real guard for the inherited public addLiquidity/removeLiquidity.
    // ====================================================================================

    function addLiquidity(AddLiquidityParams calldata) public payable virtual override returns (BalanceDelta) {
        revert LaunchHookErrors.ExternalLiquidityLocked();
    }

    function removeLiquidity(RemoveLiquidityParams calldata) public virtual override returns (BalanceDelta) {
        revert LaunchHookErrors.ExternalLiquidityLocked();
    }

    function _getAmountIn(AddLiquidityParams memory) internal virtual override returns (uint256, uint256, uint256) {
        revert LaunchHookErrors.ExternalLiquidityLocked();
    }

    function _getAmountOut(RemoveLiquidityParams memory) internal virtual override returns (uint256, uint256, uint256) {
        revert LaunchHookErrors.ExternalLiquidityLocked();
    }

    function _mint(AddLiquidityParams memory, BalanceDelta, BalanceDelta, uint256) internal virtual override {
        revert LaunchHookErrors.ExternalLiquidityLocked();
    }

    function _burn(RemoveLiquidityParams memory, BalanceDelta, BalanceDelta, uint256) internal virtual override {
        revert LaunchHookErrors.ExternalLiquidityLocked();
    }

    // ========================================================================================
    // THE PHASE-SWITCHED SWAP PATH (spec 1.4). We override _beforeSwap DIRECTLY (not the base's
    // _getUnspecifiedAmount/_getSwapFeeAmount) so we have the PoolKey AND the resolved end-user
    // `sender` in hand: BaseCustomCurve passes both to _beforeSwap (verified via deepwiki against
    // OpenZeppelin/uniswap-hooks, 2026-07-09). This is the refine-round root fix for C1 (fee on the
    // QUOTE side, not token-out) and M4 (fail-closed sell-side conservation).
    //
    // CORRECTED 2026-07-19: this comment previously also claimed H1 ("meter off the real user, not
    // the router") as fixed here. IT IS NOT FIXED AND CANNOT BE FIXED AT THIS LAYER. v4 passes
    // `msg.sender` as seen by PoolManager (see v4-core/src/libraries/Hooks.sol beforeSwap), which in
    // any routed trade is the ROUTER, not the end user. There is no "resolved end-user sender"
    // available to a hook. test/integration/LaunchLifecycle.t.sol:563 asserts the real behaviour and
    // labels it an open defect; the test is right and this comment was wrong. Consequences: bucket-3
    // accrues to the router, the anti-sniper per-wallet cap is effectively per-router, and the NF2
    // self-volume exclusion does not fire through a router. Fee capture, POL and the creator cut are
    // unaffected: this is an attribution defect, not a collection one. We call super._beforeSwap for the base's take/settle plumbing during
    // bonding, and return a zero-override during Graduated so normal pool math prices the swap.
    // ========================================================================================

    /// @notice v4 beforeSwap. Phase-switched: Bonding prices against the curve + anti-sniper and
    ///         skims the fee on the QUOTE; Graduating reverts (all-entry-point guard); Graduated
    ///         declines to override (curve OFF) and lets the always-on afterSwap splitter run.
    /// @dev REVIEW-CRITICAL (the delta accounting + phase switch). Signature matches the base
    ///      _beforeSwap (sender, key, params, hookData) -> (selector, BeforeSwapDelta, dynamicFee).
    ///
    ///      OPEN AUDIT QUESTION / KNOWN SEAM (verified 2026-07-09): BaseCustomAccounting binds to a
    ///      SINGLE poolKey at init, whereas LaunchHook is one-hook-serves-many-pools (spec 1.1).
    ///      This override reads the pool from the `key` arg (correct per-pool), but whether the
    ///      single-pool base's internal take/settle plumbing multiplexes across pools is the open
    ///      audit question the author flagged. If the base cannot multiplex, the bonding delta
    ///      accounting is authored fresh here rather than via super. Named honestly, not assumed.
    function _beforeSwap(address sender, PoolKey calldata key, SwapParams calldata params, bytes calldata hookData)
        internal
        virtual
        override
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        PoolId poolId = key.toId();
        Launch storage L = _launch[poolId];

        // All-entry-point fail-closed guard: no swap during the transient flip (inv.3, M1 parity).
        if (L.phase == Phase.Graduating) revert LaunchHookErrors.ReentrantDuringFlip();

        if (L.phase == Phase.Graduated) {
            // Curve OFF: the pool prices the swap on its own AMM. The hook COLLECTS its fee here,
            // off the swap's input, before the AMM sees it (this is the graduated-swap fee
            // collection mechanism that used to be unwired), then afterSwap accrues it accrue-only.
            // Marks this swap as graduated at entry, so afterSwap charges its side and a swap that
            // CROSSED graduation inside _bondingSwap (bonding fee already paid) is never charged twice.
            _setGradSwap(true);
            uint256 gfee = _graduatedFee(L, key, params);
            _setGradFee(gfee);
            if (gfee == 0) return (this.beforeSwap.selector, BeforeSwapDelta.wrap(0), 0);
            // A POSITIVE specified delta means the pool owes the hook that much of the INPUT
            // currency, so v4 nets it out of amountToSwap and the AMM prices only the remainder.
            // Taken as ERC-6909 claims (no real transfer needed mid-callback; the swapper's own
            // settlement backs it), which is the same escrow form the bonding path uses.
            // Gate round 1: both before-side cases charge in the QUOTE (exact-input buy: quote in;
            // exact-output sell: quote out, the AMM is asked for out + fee).
            Currency.wrap(L.quoteCurrency).take(poolManager, address(this), gfee, true);
            return (this.beforeSwap.selector, toBeforeSwapDelta(int128(uint128(gfee)), 0), 0);
        }

        // --- Bonding: price against the curve, apply the anti-sniper fee ON THE QUOTE, cross-check ---
        BeforeSwapDelta delta = _bondingSwap(poolId, L, key, sender, params);
        return (this.beforeSwap.selector, delta, 0);
    }

    /// @dev The bonding-phase curve swap: fee-on-quote (C1), fail-closed sell conservation (M4),
    ///      graduation crossing (no straddle). Returns the BeforeSwapDelta.
    /// @param sender NOT the end user. v4-core passes `msg.sender` as seen by PoolManager
    ///      (Hooks.sol callHook), which for any routed trade is the ROUTER. H1 is an OPEN DEFECT,
    ///      not a fix: bucket-3 activity, the snipe cap and the NF2 exclusion all meter the router.
    ///      Asserted deliberately at test/integration/LaunchLifecycle.t.sol:563. Corrected
    ///      2026-07-20: this comment previously claimed real-user metering and was false.
    function _bondingSwap(
        PoolId poolId,
        Launch storage L,
        PoolKey calldata key,
        address sender,
        SwapParams calldata params
    ) internal returns (BeforeSwapDelta delta) {
        bool tokenIsCurrency0 = (Currency.unwrap(key.currency0) == L.token);
        (Currency quoteCur, Currency tokenCur) =
            tokenIsCurrency0 ? (key.currency1, key.currency0) : (key.currency0, key.currency1);
        bool isBuy = tokenIsCurrency0 ? !params.zeroForOne : params.zeroForOne;
        BondingCurve.Params memory cp = BondingCurve.Params(L.basePrice, L.slope);
        uint256 feeBps = _currentFeeBps(L); // decaying punitive fee inside the snipe window

        if (isBuy) {
            // --- C1 fix: fee is a slice of the QUOTE the buyer pays, taken BEFORE the curve fill ---
            uint256 grossQuoteIn = _absSpecified(params);
            _enforceSnipeCap(poolId, L, sender, grossQuoteIn);
            uint256 fee = (grossQuoteIn * feeBps) / BPS_DENOMINATOR;
            uint256 netQuoteIn = grossQuoteIn - fee;

            (uint256 tokensOut, uint256 quoteSpent, uint256 refund, bool reached) =
                cp.fillWithCrossing(L.tokensSold, L.targetCursor, netQuoteIn);

            // S3-1 (gate round 5): on a CROSSING buy the curve fee is re-sized on the quote the
            // curve actually filled, grossed up so fee == feeBps of (quoteSpent + fee), rounded up.
            // The rest of the gross is the overflow; it is priced on the graduated AMM below at the
            // graduated rate on what fills there, and nothing is charged on any part that does not.
            uint256 curveGross = grossQuoteIn;
            if (reached && feeBps < BPS_DENOMINATOR) {
                uint256 d = BPS_DENOMINATOR - feeBps;
                uint256 f = (quoteSpent * feeBps) / d; // floored: the rate never exceeds feeBps
                if (quoteSpent + f > grossQuoteIn) f = grossQuoteIn - quoteSpent;
                fee = f;
                curveGross = quoteSpent + f;
                refund = grossQuoteIn - curveGross;
            }

            // Effects: advance the cursor on the NET quote actually consumed by the curve.
            // GLOBAL TVL CAP: refuse the deposit that would push the normalised escrow over the
            // higher of the cap this pool registered under and the cap in force now, so a lowered
            // cap never blocks an existing pool (F1). Sells are never capped. No per-buy pool cap:
            // the target was bounded at registration and the curve never fills past it.
            _chargeGlobalCap(poolId, L.quoteCurrency, quoteSpent);

            L.tokensSold += uint128(tokensOut);
            L.quoteRaised += uint96(quoteSpent);

            // --- inv.1 conservation now closes: grossQuoteIn == quoteSpent(curve) + fee + refund ---
            uint256 curveFee = fee; // portion routed to the four-bucket split
            // --- inv.10: the PUNITIVE portion of the fee routes to POL, not the split (spec 1.6) ---
            uint256 punitive = _punitivePortion(L, curveGross, feeBps);
            if (punitive > 0) {
                curveFee = fee > punitive ? fee - punitive : 0; // steady-state part still splits
                _accrueTreasuryPOL(poolId, punitive); // deepen the floor; SnipeTaxToPOL emitted below
                emit LaunchHookEvents.SnipeTaxToPOL(poolId, sender, punitive);
            }

            // Accrue-only split of the NON-punitive (steady-state) bonding fee, keyed to the REAL
            // bucket-3 activity + the NF2 creator-own-pool exclusion see `sender`, and `sender`
            // is the ROUTER in any routed trade, not the end user (corrected 2026-07-19; see the
            // note above _beforeSwap). This is the open H1 defect, not a fix.
            _accrueLockedSplit(poolId, curveFee, L.bucketBps);

            // --- CURRENCY SETTLEMENT, AUTHORED FRESH (not via super; ARCHITECTURE.md section 7) ---
            //
            // How much of the swapper's input the hook actually consumes:
            //  - crossing buy (reached): consume gross MINUS the overflow. v4 nets the unconsumed
            //    remainder back into amountToSwap, so it prices on the AMM the flip just seeded,
            //    at the same terminal price. That is the no-straddle rule honoured end to end: the
            //    curve leg is priced on the curve, the overflow leg on the graduated pool, never a
            //    blend of the two inside one fill.
            //  - ordinary buy: consume the WHOLE gross. `refund` here is only the sub-wei rounding
            //    dust fillWithCrossing reports, and it must NOT be left on the swap: a nonzero
            //    remainder would send v4 into a real AMM swap against a pool that has no liquidity
            //    until graduation, pinning slot0 to the caller's price limit and moving the pool off
            //    the curve terminal price the POL seed depends on. The dust goes to POL (it deepens
            //    the floor, spec 1.6) rather than to any team address.
            uint256 consumedQuote;
            if (reached) {
                consumedQuote = grossQuoteIn - refund;
            } else {
                if (refund > 0) _accrueTreasuryPOL(poolId, refund);
                consumedQuote = grossQuoteIn;
            }

            // The hook is owed `consumedQuote` of the quote by the pool: TAKE it as ERC-6909 claims.
            // This is the escrow _settlePOLDeltas' quote-side burn spends at the flip, so it MUST
            // land before _graduate runs.
            quoteCur.take(poolManager, address(this), consumedQuote, true);
            // The hook OWES `tokensOut` of the launch token to the pool, which pays the buyer.
            _settleTokenSide(tokenCur, L.token, tokensOut);

            if (reached) {
                _graduate(poolId, key, L); // atomic flip inside this same swap callback
                // S3-1: the overflow (`refund`) now prices on the AMM the flip just seeded. Charge
                // the graduated rate on the part of it that will fill, nothing on the rest, and pin
                // the exact AMM leg so _afterSwap refuses any fill that differs from the charge.
                (uint256 g, uint256 ammSpec) = _crossingOverflowFee(key, params, refund);
                if (g > 0) {
                    quoteCur.take(poolManager, address(this), g, true);
                    consumedQuote += g;
                    _setGradFee(g); // accrued into the split by _afterSwap, exactly what was taken
                }
                _setCrossSpec(ammSpec + 1);
            }

            delta = toBeforeSwapDelta(int128(uint128(consumedQuote)), -int128(uint128(tokensOut)));
        } else {
            // --- Sell: burn cursor down, return quote NET of the same fee treatment as buys (M4) ---
            uint256 tokensIn = _absSpecified(params);
            if (tokensIn > L.tokensSold) revert LaunchHookErrors.InvalidCurveParams(); // fail-closed
            uint256 grossRefund = BondingCurve.refundToSell(cp, L.tokensSold, L.tokensSold - tokensIn);
            // --- M4 fail-closed: never refund more quote than the curve actually escrowed ---
            // FULL UNWIND is the one case where the guard fired on correct behaviour. Every swap
            // floors its own integral, so the curve integral and the escrow drift apart by a few
            // wei over a launch's life (measured 2026-07-19 by the graduation-crossing invariant
            // campaign: ~1 wei per curve op, 33 wei over 36 ops, non-converging). On a full exit
            // that made the LAST holder unable to sell their whole balance: the integral asked for
            // 1 wei more than escrow held, so a "sell max" reverted. Bisection showed balance-1,
            // -10 and -1_000 all still reverted; only -1_000_000 cleared it.
            //
            // On a full unwind the correct refund is definitionally the entire remaining escrow:
            // the cursor goes to zero, so no tokens remain outstanding and nothing in escrow is
            // owed to anyone else. Clamping DOWN to `quoteRaised` is therefore an accounting
            // identity, not a tolerance, and it can never over-pay: escrow is the hard ceiling.
            // Both counters land on exactly zero.
            //
            // Partial sells keep the original fail-closed revert unchanged. There, escrow headroom
            // must remain for the holders who are still in, so an integral exceeding escrow is a
            // real curve fault and must not be papered over.
            if (tokensIn == L.tokensSold) {
                if (grossRefund > L.quoteRaised) grossRefund = L.quoteRaised;
            } else if (grossRefund > L.quoteRaised) {
                revert LaunchHookErrors.InvalidCurveParams();
            }

            uint256 fee = (grossRefund * feeBps) / BPS_DENOMINATOR;
            uint256 netRefund = grossRefund - fee;

            // Effects before the token burn (interaction): update the cursor and escrow.
            L.tokensSold -= uint128(tokensIn);
            L.quoteRaised -= uint96(grossRefund); // full gross leaves escrow; fee is retained/split
            escrowedByQuote[L.quoteCurrency] -= grossRefund;
            escrowedTotal -= _norm(grossRefund, _capState[poolId].quoteDecimals);

            // Punitive-to-POL applies on sells inside the window too (symmetry, spec 1.6).
            uint256 punitive = _punitivePortion(L, grossRefund, feeBps);
            uint256 sellFee = fee;
            if (punitive > 0) {
                sellFee = fee > punitive ? fee - punitive : 0;
                _accrueTreasuryPOL(poolId, punitive);
                emit LaunchHookEvents.SnipeTaxToPOL(poolId, sender, punitive);
            }
            _accrueLockedSplit(poolId, sellFee, L.bucketBps);

            // --- CURRENCY SETTLEMENT, AUTHORED FRESH ---
            // The seller's tokens arrive through the POOL (v4 nets the swapper's side), so the hook
            // TAKES them as ERC-6909 claims rather than calling burnFrom on the seller. That is both
            // the only thing that can work inside the callback (the PoolManager has not yet been paid
            // when beforeSwap runs, so there are no real tokens to pull) and strictly safer: the hook
            // never needs, and no longer exercises, the power to burn an arbitrary holder's balance.
            //
            // Supply stays backed (inv.2) by a claims-first identity that holds after every swap:
            //     totalSupply == tokensSold + (token claims the hook holds) + disclosed pre-mint
            // A sell moves tokens from the cursor into the hook's claim balance; the next buy spends
            // those claims BEFORE minting anything new (see _settleTokenSide), so the sold-back
            // inventory is genuinely re-sold rather than re-minted.
            tokenCur.take(poolManager, address(this), tokensIn, true);
            // Pay the seller out of the escrowed quote claims (gross minus the retained fee).
            quoteCur.settle(poolManager, address(this), netRefund, true);

            delta = toBeforeSwapDelta(int128(uint128(tokensIn)), -int128(uint128(netRefund)));
        }
    }

    // ========================================================================================
    // THE GRADUATION FLIP (spec 1.5): the single most review-critical function. Atomic, all-or-
    // nothing, permissionless, state-triggered. Curve OFF -> POL seeded -> mint renounced ->
    // splitter armed -> phase Graduated, all in one block inside the crossing swap.
    // ========================================================================================

    // ========================================================================================
    // REVIEW-CRITICAL: THE GRADUATION FLIP. This is the single most review-critical function
    // in the suite (the one place funds move at graduation; the moat and the honeypot in one).
    // Deepest audit focus: atomicity, the transient all-entry-point guard, AMM/curve continuity,
    // and POL-seed delta settlement.
    // ========================================================================================

    /// @notice Execute the graduation flip. Called ONLY from _bondingSwap when the crossing buy
    ///         lands the cursor exactly at targetCursor (spec 1.4.3). Never an admin call.
    /// @dev REVIEW-CRITICAL: THE FLIP. Ordering is load-bearing (security-review L1 / inv.3):
    ///        (a) set phase = Graduating (arms the all-entry-point guard);
    ///        (b) seed POL (accumulated quoteRaised + remaining curve inventory) into the SAME
    ///            PoolId, guarded by _insideFlip so beforeAddLiquidity whitelists ONLY this add;
    ///        (c) renounce mint on the token (permanent, verifiable);
    ///        (d) arm the always-on splitter (implicit: phase Graduated routes afterSwap to it);
    ///        (e) set phase = Graduated;
    ///        (f) emit Graduated.
    ///      Atomicity: any revert anywhere leaves phase == Bonding with zero mutation (the whole
    ///      crossing swap reverts, so the state changes above roll back together). There is no
    ///      reachable state with mint live and the launch part-graduated, and none where the
    ///      splitter is armed but POL unseeded (inv.3, L1).
    ///      Continuity (inv.5): POL is seeded at the FINAL curve marginal price, so AMM opening
    ///      price == curve terminal price within rounding (no discontinuity to arbitrage).
    function _graduate(PoolId poolId, PoolKey calldata key, Launch storage L) internal {
        // (a) arm the transient all-entry-point guard for the Graduating state.
        L.phase = Phase.Graduating;
        // The raise becomes POL at the flip: it is no longer bonding escrow under the caps.
        escrowedByQuote[L.quoteCurrency] -= L.quoteRaised;
        escrowedTotal -= _norm(L.quoteRaised, _capState[poolId].quoteDecimals);

        // POL is funded from the escrowed quote PLUS the anti-sniper punitive tax (spec 1.6: the
        // tax deepens POL, not the team) PLUS the remaining unsold curve inventory as the token side.
        uint256 quoteForPOL = uint256(L.quoteRaised) + _polAccrued(poolId);
        uint256 remainingInventory = _remainingCurveInventory(L);

        // (b) seed POL into the same PoolId at the final curve marginal price. The _insideFlip flag
        //     whitelists this one liquidity add through the otherwise-locked beforeAddLiquidity.
        _setInsideFlip(true);
        _seedPOL(poolId, key, L, quoteForPOL, remainingInventory);
        _setInsideFlip(false);

        // (c) renounce mint permanently (AFTER POL is seeded, spec 1.5c / L1).
        LaunchToken(L.token).renounceMint();

        // (d) the splitter is armed implicitly: with phase == Graduated, afterSwap routes every
        //     future swap's fee into the accrue-only four-bucket split (no separate arm flag needed).

        // (e) finalize.
        L.phase = Phase.Graduated;

        // (f) emit for the graduated badge / subgraph (spec 1.9).
        emit LaunchHookEvents.Graduated(poolId, quoteForPOL, remainingInventory);
    }

    /// @notice Seed the protocol-owned full-range liquidity position into the SAME PoolId, at the
    ///         curve terminal price so AMM opening price == curve terminal price (H2 / invariant 5).
    /// @dev REVIEW-CRITICAL: this is the POL seed, the deepest audit focus alongside the flip.
    ///      authored against the v4 IPoolManager.modifyLiquidity signature verified via
    ///      deepwiki (Uniswap/v4-core, 2026-07-09):
    ///        modifyLiquidity(PoolKey, ModifyLiquidityParams{tickLower,tickUpper,liquidityDelta,salt},
    ///                        bytes hookData) returns (BalanceDelta callerDelta, BalanceDelta feesAccrued)
    ///      This runs INSIDE the swap's existing unlock callback (the PoolManager is already unlocked
    ///      for this tx; verified: a hook adding liquidity from within a hook callback does NOT call
    ///      unlock again). Ordering: set the pool price to the terminal marginal price, add full-range
    ///      liquidity, then settle the owed currency deltas (settle the quote + tokens the position
    ///      consumes) so the unlock callback nets to zero (v4 reverts otherwise).
    ///
    ///      NON-CUSTODY: the position is owned by THIS contract; the ModifyLiquidityParams.salt binds
    ///      it to the hook, and there is NO function anywhere that removes it (inv.6/24). The seeded
    ///      quote + tokens leave the hook's escrow and become pool liquidity, never withdrawable.
    ///
    ///      SEAM (the two lines that cannot be pinned without a real v4 checkout + math lib):
    ///        (1) the exact `liquidityDelta` = LiquidityAmounts.getLiquidityForAmounts(...) from the
    ///            terminal sqrtPrice, the full-range bounds, and (quoteForPOL, tokensForPOL);
    ///        (2) the precise settle/take currency-delta sequence for the position's two sides.
    ///      Both are marked inline. The rest (price set, modifyLiquidity call, full-range ticks,
    ///      hook-owned salt) is authored, not a bare revert.
    function _seedPOL(PoolId poolId, PoolKey calldata key, Launch storage L, uint256 quoteForPOL, uint256 tokensForPOL)
        internal
    {
        // H2 / inv.5: the pool is ALREADY sitting at the curve terminal marginal price, because
        // registerLaunch hands that price to the factory and the factory initializes the pool with
        // it, and nothing during bonding moves slot0 (every bonding swap is consumed in full, so v4
        // sees amountToSwap == 0 and Pool.swap early-returns before touching slot0). So the flip does
        // not have to move the price, and invariant 5 holds by construction rather than by a
        // price-nudging swap inside the flip. The value is recomputed here from the curve (never read
        // from a stored field) so it stays a real check, not a self-confirming one.
        uint160 terminalSqrtPriceX96 = _curveTerminalSqrtPriceX96(L, key);
        // The token side is NOT pre-minted: _settlePOLDeltas mints exactly the amount the position
        // actually consumes (claims-first), so a full-range add that is capped by the min-of-both-
        // sides rule can never leave freshly minted, unbacked tokens stranded in the hook.

        // Full-range position bounds (min/max usable ticks for the pool's tickSpacing).
        int24 tickLower = TickMath.minUsableTick(key.tickSpacing);
        int24 tickUpper = TickMath.maxUsableTick(key.tickSpacing);

        // Map (quoteForPOL, tokensForPOL) onto the pool's SORTED (currency0, currency1) order. The
        // launch token is one of the two pool currencies; the quote is the other. This orientation is
        // the same one _isBuy uses, kept consistent so the POL seed and the swap agree on which side
        // is the token.
        bool tokenIsCurrency0 = (Currency.unwrap(key.currency0) == L.token);
        (uint256 amount0, uint256 amount1) =
            tokenIsCurrency0 ? (tokensForPOL, quoteForPOL) : (quoteForPOL, tokensForPOL);

        // GRADUATION SEAM (POL seed at the terminal price): the liquidity for a full-range position
        // that holds (amount0, amount1) at the curve terminal price. Authored against v4 periphery
        // LiquidityAmounts (2026-07-17, hold lifted: SIGMA=1e36 curve + real terminal price landed).
        int256 liquidityDelta = _polLiquidityDelta(terminalSqrtPriceX96, tickLower, tickUpper, amount0, amount1);

        // RESIDUAL FAIL-SAFE, and it should no longer fire on a normal launch. The POL curve reserve
        // (POL_RESERVE_BPS, operator-signed 2026-07-18) is what fixed the real problem: `_deriveCurve`
        // now solves over the SELLABLE supply, so the graduation cursor lands strictly below
        // `curveSupply` and `tokensForPOL` is the reserve, not zero. A normal graduation therefore
        // seeds real, nonzero, two-sided POL (asserted in
        // test_graduation_seedsRealTwoSidedPOL).
        //
        // The guard stays for the degenerate corners that can still round the liquidity to zero (a
        // dust-sized curveSupply, or a target so small the escrowed quote rounds away). v4 reverts
        // CannotUpdateEmptyPosition on a zero-liquidity modifyLiquidity, which would make the crossing
        // buy revert forever and leave the launch PERMANENTLY STUCK at the target with quote escrowed
        // and no way out. That is the worst available failure, so the flip skips the empty add and
        // completes: the phase machine finishes, mint is renounced, and the escrow stays
        // non-custodial (no path moves it to any admin).
        if (liquidityDelta == 0) {
            emit LaunchHookEvents.Graduated(poolId, 0, 0);
            return;
        }

        ModifyLiquidityParams memory mp = ModifyLiquidityParams({
            tickLower: tickLower,
            tickUpper: tickUpper,
            liquidityDelta: liquidityDelta,
            salt: bytes32(uint256(uint160(address(this)))) // hook-owned position, deterministic salt
        });

        // Add the POL into the SAME PoolId (graduate in place). We are inside the swap's unlock
        // callback, so this does NOT re-enter unlock.
        (BalanceDelta callerDelta,) = poolManager.modifyLiquidity(key, mp, "");

        // GRADUATION SEAM (graduate-in-place settlement): settle the currency deltas the position owes
        // so the unlock callback nets to zero (v4 reverts otherwise). Authored below against
        // CurrencySettler; see _settlePOLDeltas for the burn-vs-transfer reasoning per side.
        _settlePOLDeltas(key, L, callerDelta);
    }

    // ========================================================================================
    // afterSwap: bonding counters, OR the always-on post-graduation splitter (spec 1.4/1.8).
    // ========================================================================================

    /// @notice v4 afterSwap. Bonding: meter graduation-progress + participation counters. Graduated:
    ///         run the accrue-only fee-split on the graduated pool's trading fee.
    /// @dev REVIEW-CRITICAL (the always-on splitter). STEADY-STATE reentrancy invariant
    ///      (inv.16), DISTINCT from the Graduating guard: during a Graduated split, no external
    ///      recipient can re-enter, which holds BY CONSTRUCTION because the split is accrue-only
    ///      (no external call on the swap path, inv.15). We still take the _splitLock mutex as
    ///      defense-in-depth (Mastering Ethereum, the mutex technique) and order effects before any
    ///      (nonexistent, by design) interaction (checks-effects-interactions).
    ///      Signature matches the v4 IHooks.afterSwap the base exposes; shown in provisional form.
    function _afterSwap(
        address,
        PoolKey calldata key,
        SwapParams calldata params,
        BalanceDelta delta,
        bytes calldata
    )
        internal
        override
        returns (bytes4, int128)
    {
        PoolId poolId = key.toId();
        Launch storage L = _launch[poolId];

        // M1 / invariant 3: afterSwap is an entry point, so it must be fail-closed during the
        // transient Graduating state exactly like beforeSwap/beforeAddLiquidity. Uniform guard.
        if (L.phase == Phase.Graduating) revert LaunchHookErrors.ReentrantDuringFlip();

        if (L.phase == Phase.Graduated) {
            if (_splitLock()) revert LaunchHookErrors.ReentrantSteadyState();
            _setSplitLock(true);
            // The fee was already COLLECTED as claims in _beforeSwap; read the exact collected
            // amount off the transient carrier and clear it, so the split can never accrue a wei
            // the hook did not take. Zero on the graduation-crossing swap (it entered in Bonding).
            uint256 fee = _gradFee();
            _setGradFee(0);
            int128 afterFee;
            uint256 cs = _crossSpec();
            if (cs != 0) {
                // S3-1: the swap that crossed graduation. Its overflow leg must have filled exactly
                // what beforeSwap charged for, else the graduated fee would sit on quote that never
                // moved, or quote would move without its fee. Fail closed.
                _setCrossSpec(0);
                int128 cq = Currency.unwrap(key.currency0) == L.quoteCurrency ? delta.amount0() : delta.amount1();
                uint256 cmoved = cq < 0 ? uint256(uint128(-cq)) : uint256(uint128(cq));
                if (cmoved != cs - 1) revert LaunchHookErrors.GraduatedPartialFill();
            }
            if (_gradSwap()) {
                _setGradSwap(false);
                // After-side cases, charged on the UNSPECIFIED currency, which is the quote:
                // exact-input sell (quote out) and exact-output buy (quote in).
                bool exactIn = params.amountSpecified < 0;
                bool buy = _isBuy(L, key, params);
                if (exactIn == buy && fee > 0) {
                    // Round 4: the before-side fee was sized on the SPECIFIED amount. If the AMM hit
                    // the price limit and filled less, that fee would exceed 1.00% of the quote that
                    // actually moved (measured: 29,785 fee on a 29,788 gross). A before-side swap must
                    // fill in full, so the raw AMM quote leg equals specified -/+ fee exactly.
                    int128 rq = Currency.unwrap(key.currency0) == L.quoteCurrency ? delta.amount0() : delta.amount1();
                    uint256 moved = rq < 0 ? uint256(uint128(-rq)) : uint256(uint128(rq));
                    uint256 spec = exactIn ? uint256(-params.amountSpecified) - fee : uint256(params.amountSpecified) + fee;
                    if (moved != spec) revert LaunchHookErrors.GraduatedPartialFill();
                }
                if (exactIn != buy) {
                    bool quoteIs0 = Currency.unwrap(key.currency0) == L.quoteCurrency;
                    int128 q = quoteIs0 ? delta.amount0() : delta.amount1();
                    uint256 quoteAbs = q < 0 ? uint256(uint128(-q)) : uint256(uint128(q));
                    // exact-input sell: quoteAbs is the GROSS quote out, fee is 1.00% of it.
                    // exact-output buy: quoteAbs is the AMM input, and the swapper pays it PLUS the
                    // fee, so the fee is grossed up to exactly 1.00% of the total paid (F6).
                    uint256 f = buy ? _grossUpFee(quoteAbs) : (quoteAbs * GRADUATED_FEE_BPS) / BPS_DENOMINATOR;
                    if (f > 0) {
                        Currency.wrap(L.quoteCurrency).take(poolManager, address(this), f, true);
                        afterFee = int128(uint128(f));
                        fee += f;
                    }
                }
            }
            _accrueLockedSplit(poolId, fee, L.bucketBps); // accrual only, no transfer out (inv.15)
            _setSplitLock(false);
            return (this.afterSwap.selector, afterFee);
        }
        // Bonding-phase progress + participation counters are updated in _bondingSwap already; a
        // second metering here would double-count, so afterSwap does not re-meter bonding trades.
        return (this.afterSwap.selector, int128(0));
    }

    // ========================================================================================
    // REFERRAL BINDING MOVED OUT (2026-07-19). It is now `ReputationRegistry.bindReferrer`, written
    // only by `TokenFactory`. See `src/reputation/ReputationRegistry.sol`.
    //
    // ON THE "ACTIVITY METERING THAT FEEDS BUCKET 3": what `bindReferrer` did here was emit an
    // `ActivityMetered` event with a score weight of ZERO. It wrote no score, moved no value, and
    // fed bucket 3 with nothing, so there was no metering to carry across with it. The REAL
    // bucket-3 metering is `FeeRouter._accrueSplit`, and it deliberately did NOT move: it runs on
    // the accrue-only swap hot path, where invariant 15 forbids any external call, and it is
    // per-pool reward ACCOUNTING rather than the reputation graph. Moving it would have meant
    // either an external call on every swap or a second writer on the registry, and each of those
    // breaks a ratified constraint. Flagged for the operator rather than forced.
    // ========================================================================================

    // ========================================================================================
    // LIQUIDITY LOCK (spec 1.2 / 1.5 / M1): lock external LPing during bonding + the flip; the
    // flip's own POL add is the ONLY whitelisted add, distinguished by _insideFlip (never by caller).
    // ========================================================================================

    /// @notice Block external liquidity adds during bonding and the flip; allow ONLY the flip's own
    ///         POL-seeding add (whitelisted by the transient _insideFlip flag, not by caller, M1).
    /// @dev REVIEW-CRITICAL (the flip's fail-closed all-entry-point guard). During Graduating,
    ///      every non-flip add reverts. Post-graduation, external LPing UNLOCKS (normal v4 pool).
    function _beforeAddLiquidity(address, PoolKey calldata key, ModifyLiquidityParams calldata, bytes calldata)
        internal
        view
        override
        returns (bytes4)
    {
        PoolId poolId = key.toId();
        Phase phase = _launch[poolId].phase;
        if (phase == Phase.Graduating) {
            // Only the flip's own POL add may pass (whitelisted by the transient flag).
            if (!_insideFlip()) revert LaunchHookErrors.ReentrantDuringFlip();
        } else if (phase == Phase.Bonding) {
            revert LaunchHookErrors.ExternalLiquidityLocked(); // no shadow positions during bonding
        }
        // Graduated: external LPing is allowed (fall through).
        return this.beforeAddLiquidity.selector;
    }

    /// @notice Block external liquidity removes during bonding and the flip (symmetric to add).
    function _beforeRemoveLiquidity(address, PoolKey calldata key, ModifyLiquidityParams calldata, bytes calldata)
        internal
        view
        override
        returns (bytes4)
    {
        PoolId poolId = key.toId();
        Phase phase = _launch[poolId].phase;
        if (phase == Phase.Graduating) revert LaunchHookErrors.ReentrantDuringFlip();
        if (phase == Phase.Bonding) revert LaunchHookErrors.ExternalLiquidityLocked();
        // Note: the protocol-owned POL itself has NO remove path exposed to any admin (spec 3.1);
        // graduated external LPs may remove their OWN positions normally.
        return this.beforeRemoveLiquidity.selector;
    }

    // ========================================================================================
    // beforeInitialize (spec 1.2): validate + set Bonding. Also the pause-new-launches gate.
    // ========================================================================================

    function _beforeInitialize(address, PoolKey calldata, uint160) internal view override returns (bytes4) {
        // Pause blocks NEW launches only; existing launches are untouched (spec 3.3, fail-open).
        if (pauseExpiry != 0 && block.timestamp < pauseExpiry) revert LaunchHookErrors.NewLaunchesArePaused();
        return this.beforeInitialize.selector;
    }

    // ========================================================================================
    // PULL-BASED CLAIMS (spec 1.8 / 3.1). The concrete transfers use the fee asset; shown as the
    // settle + pay shape. NO push on the swap path ever reaches here.
    // ========================================================================================

    /// @inheritdoc ILaunchHook
    function claimCreatorFee(PoolId poolId) external override {
        uint256 amount = _settleCreatorClaim(poolId, msg.sender); // effect: advances watermark
        _payout(poolId, msg.sender, amount); // interaction: transfer the fee asset
        emit LaunchHookEvents.CreatorFeeClaimed(poolId, msg.sender, amount);
    }

    /// @inheritdoc ILaunchHook
    function claimRewards(PoolId poolId, uint256 epochIndex) external override {
        // L3: the caller names which epoch to pull, so earned-but-unclaimed prior epochs are always
        // reachable (not just the current epoch). O(1) per call.
        uint256 amount = _settleRewardClaim(poolId, msg.sender, epochIndex);
        _payout(poolId, msg.sender, amount);
        emit LaunchHookEvents.RewardsClaimed(poolId, msg.sender, amount);
    }

    /// @inheritdoc ILaunchHook
    function claimRewardsRange(PoolId poolId, uint256 fromEpoch, uint256 toEpoch) external override {
        // Bounded by the caller-supplied range (never the participant set), so no gas-DoS (inv.20).
        // A per-epoch NothingToClaim is skipped rather than reverting the whole range.
        uint256 total;
        for (uint256 i = fromEpoch; i <= toEpoch; ++i) {
            try this._settleRewardClaimExternal(poolId, msg.sender, i) returns (uint256 amt) {
                total += amt;
            } catch {
                // no activity / already claimed in this epoch; skip it.
            }
        }
        if (total == 0) revert LaunchHookErrors.NothingToClaim();
        _payout(poolId, msg.sender, total);
        emit LaunchHookEvents.RewardsClaimed(poolId, msg.sender, total);
    }

    /// @dev External shim so claimRewardsRange can try/catch per-epoch settlement without aborting
    ///      the whole range on one empty epoch. Self-call only (msg.sender == address(this)); it does
    ///      NOT pay out (the range caller aggregates and pays once), it only advances the watermark.
    function _settleRewardClaimExternal(PoolId poolId, address caller, uint256 epochIndex) external returns (uint256) {
        if (msg.sender != address(this)) revert LaunchHookErrors.NotBeneficiary();
        return _settleRewardClaim(poolId, caller, epochIndex);
    }

    /// @inheritdoc ILaunchHook
    function sweepTreasury(PoolId poolId) external override {
        uint256 amount = _settleTreasurySweep(poolId);
        _payout(poolId, treasury, amount);
        emit LaunchHookEvents.TreasurySwept(poolId, treasury, amount);
    }

    /// @notice Pay `amount` of the launch's quote asset out to `to`. This is the ONE place value
    ///         ever leaves the hook to a bucket beneficiary, so read it as the whole withdrawal
    ///         surface: there is no other exit.
    ///
    /// @dev REVIEW-CRITICAL. Authored 2026-07-19 (was a placeholder that returned without
    ///      moving anything, so every bucket accrued correctly and nothing could ever be withdrawn).
    ///
    ///      WHERE THE MONEY ACTUALLY IS. The hook never holds fee assets as plain ERC-20 or ETH. It
    ///      holds them as v4 ERC-6909 CLAIMS against the PoolManager, minted by the `take(...,
    ///      claims: true)` calls on the fee-collection paths: the bonding buy takes `consumedQuote`
    ///      (fee included), the bonding sell retains the fee by settling only `netRefund` back to
    ///      the seller, and the graduated path takes `gfee` in `_beforeSwap`. The graduation flip
    ///      spends only `quoteRaised + polAccrued` of that balance on the POL position, so what
    ///      survives the flip is exactly the accrued buckets. So a payout is not a transfer the hook
    ///      can make on its own: it is a burn of the hook's claims followed by a withdrawal from the
    ///      PoolManager, and both must happen inside a v4 lock.
    ///
    ///      WHY IT UNLOCKS. `burn` and `take` are `onlyWhenUnlocked`, and a claim call arrives
    ///      outside any v4 callback, so the hook opens its own lock. The two steps net to zero
    ///      within it: `burn` credits the hook by `amount`, `take` spends exactly that credit and
    ///      sends the real asset to `to`. Nothing else touches the lock, so the callback balances by
    ///      construction and v4's CurrencyNotSettled check cannot be left holding a delta.
    ///
    ///      REENTRANCY. Every caller has ALREADY advanced its watermark before reaching here
    ///      (checks-effects-interactions), so a recipient that re-enters is owed nothing on the
    ///      second pass and settles to zero. Independently of that, a reentrant claim would try to
    ///      call `poolManager.unlock` while the manager is already unlocked, which v4 rejects with
    ///      `AlreadyUnlocked`. The accounting makes reentrancy harmless; the lock makes it
    ///      impossible. Both, deliberately (Mastering Ethereum, the mutex technique).
    ///
    ///      FAIL-CLOSED ON UNDER-BACKING. If the accrued buckets ever exceeded the claims the hook
    ///      actually holds, `take` reverts inside the callback and the whole claim reverts, watermark
    ///      included. A claim that cannot be backed fails rather than half-paying, which is the
    ///      right side to fail on for the one function an auditor reads (Anderson, fail-safe
    ///      defaults).
    ///
    ///      NON-CUSTODY IS UNCHANGED. This pays only what a bucket already accrued to the caller
    ///      (or, for the sweep, to the immutable treasury). It cannot reach the POL position, the
    ///      escrowed curve quote, or `polAccrued`: those are not bucket balances and no caller here
    ///      settles against them (inv. 6 / 24).
    function _payout(PoolId poolId, address to, uint256 amount) internal {
        if (amount == 0) return;
        poolManager.unlock(abi.encode(_launch[poolId].quoteCurrency, to, amount));
    }

    /// @notice The v4 unlock callback. On this hook it serves EXACTLY ONE caller, `_payout`.
    /// @dev Fully overrides BaseCustomCurve's callback rather than extending it. The base's version
    ///      exists to settle the inherited LP-share add/remove path, and that whole surface is
    ///      permanently disabled here (addLiquidity / removeLiquidity / _getAmountIn / _getAmountOut
    ///      / _mint / _burn all revert ExternalLiquidityLocked), so the base body is unreachable on
    ///      this contract and is deliberately not kept as a fallback branch: a second live decode of
    ///      attacker-influenced callback data is exactly the kind of surface this hook should not
    ///      carry. It also reads `poolKey()`, which this hook never binds.
    ///
    ///      `onlyPoolManager` is the whole access-control story: only the PoolManager can call this,
    ///      and it only calls it from inside the `unlock` that `_payout` itself opened, so the
    ///      decoded arguments can only be ones `_payout` just encoded.
    function unlockCallback(bytes calldata rawData) public virtual override onlyPoolManager returns (bytes memory) {
        (address quote, address to, uint256 amount) = abi.decode(rawData, (address, address, uint256));
        Currency currency = Currency.wrap(quote);
        // Burn the hook's ERC-6909 claims, which credits the hook `amount` inside this lock.
        currency.settle(poolManager, address(this), amount, true);
        // Spend exactly that credit, sending the real asset (native or ERC-20) to the beneficiary.
        currency.take(poolManager, to, amount, false);
        return "";
    }

    // ========================================================================================
    // PAUSE (spec 3.3): pause-NEW-launches only, bounded/auto-expiring, no fund authority.
    // ========================================================================================

    /// @notice Pause new launches for a bounded window (auto-expires; M4). No effect on existing
    ///         launches (they keep trading and can graduate), and NO fund authority.
    /// @param duration seconds until auto-expiry (bounded so a compromised guardian cannot freeze
    ///        launches forever, security-review M4).
    function pauseNewLaunches(uint64 duration) external {
        if (msg.sender != pauseGuardian) revert LaunchHookErrors.NotAuthorizedToUnpause();
        require(duration <= 7 days, "pause: too long"); // provisional bound; operator confirms
        pauseExpiry = uint64(block.timestamp) + duration;
        emit LaunchHookEvents.NewLaunchesPaused(msg.sender, pauseExpiry);
    }

    /// @notice Unpause early (guardian). Auto-expiry also lifts the pause without any call.
    function unpauseNewLaunches() external {
        if (msg.sender != pauseGuardian) revert LaunchHookErrors.NotAuthorizedToUnpause();
        pauseExpiry = 0;
        emit LaunchHookEvents.NewLaunchesUnpaused(msg.sender);
    }

    // ========================================================================================
    // GATE ROUND 1 SURFACE (2026-11-02): locked-fee view, caps, crew stream, buyback vault.
    // ========================================================================================

    /// @notice The locked economics, for any reader: curve rate, graduated rate, and the split
    ///         [protocol, creator, crew, buyback] in bps.
    function lockedFeeConfig() external pure returns (uint16 curveFeeBps, uint16 graduatedFeeBps, uint16[4] memory split) {
        return (CURVE_FEE_BPS, GRADUATED_FEE_BPS, [PROTOCOL_BPS, CREATOR_BPS, CREW_BPS, BUYBACK_BPS]);
    }

    function _isLockedSplit(uint16[4] calldata b) internal pure returns (bool) {
        return b[0] == PROTOCOL_BPS && b[1] == CREATOR_BPS && b[2] == CREW_BPS && b[3] == BUYBACK_BPS;
    }

    /// @notice Guardian sets the caps, never above the hard ceilings (18-decimal units).
    ///         A lowered cap binds NEW launches only (an existing pool is checked against the cap it
    ///         registered under), the global cap is floored at the escrow already held, and the
    ///         written values bind below the defaults for CAP_LOWER_WINDOW only (F1). It never blocks
    ///         a sell, a claim, a sweep, or a buy on an existing pool.
    function setTvlCaps(uint256 newPoolCap, uint256 newGlobalCap) external {
        if (msg.sender != pauseGuardian) revert LaunchHookErrors.NotAuthorizedToUnpause();
        if (newPoolCap > MAX_POOL_CAP || newGlobalCap > MAX_GLOBAL_CAP) revert LaunchHookErrors.CapAboveHardLimit();
        uint256 floor_ = escrowedTotal;
        if (newGlobalCap < floor_) newGlobalCap = floor_;
        // S3-2 (gate round 5): direction is per write. A write at or above the permanent value is a
        // raise and becomes permanent; a write below it is a lower and expires back to the
        // permanent value, never to itself. The escrow floor cannot turn a lower into a lasting
        // value: escrow never exceeds the permanent cap, so a floored lower is either below it
        // (expires) or equal to it (no change).
        if (newPoolCap >= _permanentCap(_poolCapBase, DEFAULT_POOL_CAP)) _poolCapBase = newPoolCap;
        if (newGlobalCap >= _permanentCap(_globalCapBase, DEFAULT_GLOBAL_CAP)) _globalCapBase = newGlobalCap;
        _poolCapSet = newPoolCap;
        _globalCapSet = newGlobalCap;
        uint64 expiry = uint64(block.timestamp) + CAP_LOWER_WINDOW;
        capsExpiry = expiry;
        emit LaunchHookEvents.TvlCapsSet(newPoolCap, newGlobalCap);
        emit LaunchHookEvents.TvlCapsExpiry(expiry);
    }

    /// @notice The effective per-pool cap (18-decimal units), bounding a graduation target at launch.
    function poolCap() public view returns (uint256) {
        return _effectiveCap(_poolCapSet, _poolCapBase, DEFAULT_POOL_CAP);
    }

    /// @notice The effective global cap (18-decimal units) on the normalised sum of bonding escrow.
    function globalCap() public view returns (uint256) {
        return _effectiveCap(_globalCapSet, _globalCapBase, DEFAULT_GLOBAL_CAP);
    }

    /// @dev Inside the window the written value holds. Outside it a value under the default reads as
    ///      the default, so a lowered cap can never outlive the pause bound and a clone (storage 0,
    ///      expiry 0) reads the default.
    function _effectiveCap(uint256 set, uint256 base, uint256 dflt) internal view returns (uint256) {
        if (block.timestamp < capsExpiry) return set;
        return _permanentCap(base, dflt);
    }

    function _permanentCap(uint256 base, uint256 dflt) internal pure returns (uint256) {
        return base > dflt ? base : dflt;
    }

    /// @dev Book a bonding deposit against the global cap (see the TVL CAPS block for the rule).
    function _chargeGlobalCap(PoolId poolId, address quoteCurrency, uint256 quoteSpent) internal {
        PoolCapState memory cs = _capState[poolId];
        uint256 total = escrowedTotal + _norm(quoteSpent, cs.quoteDecimals);
        uint256 gNow = globalCap();
        uint256 ceiling = gNow > cs.globalCapAtLaunch ? gNow : uint256(cs.globalCapAtLaunch);
        if (total > ceiling) revert LaunchHookErrors.TvlCapExceeded();
        escrowedTotal = total;
        escrowedByQuote[quoteCurrency] += quoteSpent;
    }

    /// @dev amount in a quote's raw units, normalised to 18 decimals. Exact: decimals <= 18 is
    ///      enforced at registration, so this is a multiplication and never rounds.
    function _norm(uint256 amount, uint8 dec) internal pure returns (uint256) {
        return amount * 10 ** (18 - uint256(dec));
    }

    /// @dev The quote's decimals: 18 for native, else decimals(). Fail closed: a quote whose
    ///      decimals() reverts, returns short data, or exceeds 18 cannot launch (F3).
    function _quoteDecimals(address q) internal view returns (uint8) {
        if (q == address(0)) return 18;
        (bool ok, bytes memory ret) = q.staticcall(abi.encodeWithSignature("decimals()"));
        if (!ok || ret.length < 32) revert LaunchHookErrors.QuoteDecimalsUnsupported();
        uint256 d = abi.decode(ret, (uint256));
        if (d > 18) revert LaunchHookErrors.QuoteDecimalsUnsupported();
        return uint8(d);
    }

    /// @notice The crew escrow identity for a pool: a deterministic address derived from the PoolId.
    ///         The crew bucket is credited to it in the hook's ledger and leaves only via sweepCrew.
    function crewEscrowOf(PoolId poolId) public pure returns (address) {
        return address(uint160(uint256(keccak256(abi.encodePacked("untoll.crew.escrow", PoolId.unwrap(poolId))))));
    }

    /// @notice Register or rotate a pool's crew key. First set: protocol (deployOwner) only.
    ///         After that: only the current crew key can rotate it, so the protocol cannot redirect it.
    function setCrewKey(PoolId poolId, address key) external {
        if (key == address(0)) revert LaunchHookErrors.ZeroAddress();
        if (_launch[poolId].token == address(0)) revert LaunchHookErrors.LaunchNotFound();
        address current = crewKeyOf[poolId];
        if (current == address(0) ? msg.sender != deployOwner : msg.sender != current) {
            revert LaunchHookErrors.NotCrewKey();
        }
        if (current == address(0)) {
            crewKeyOf[poolId] = key;
            emit LaunchHookEvents.CrewKeySet(poolId, key);
            return;
        }
        // S3-4 (gate round 5): a rotation is two-step. The current key only PROPOSES; the key
        // stays with it until the proposed address proves it can call by accepting. An address
        // that can never call can never become the key, so the escrow cannot strand.
        pendingCrewKeyOf[poolId] = key;
        emit LaunchHookEvents.CrewKeyProposed(poolId, current, key);
    }

    /// @notice The proposed crew key accepts the rotation (S3-4).
    function acceptCrewKey(PoolId poolId) external {
        if (msg.sender != pendingCrewKeyOf[poolId] || msg.sender == address(0)) {
            revert LaunchHookErrors.NoPendingCrewKey();
        }
        crewKeyOf[poolId] = msg.sender;
        delete pendingCrewKeyOf[poolId];
        emit LaunchHookEvents.CrewKeySet(poolId, msg.sender);
    }

    function claimableCrew(PoolId poolId) external view returns (uint256) {
        BucketAccrual storage a = _accrual[poolId];
        return (a.crewAccrued - a.crewSwept) / ACC_PRECISION;
    }

    /// @notice Sweep the pool's crew bucket. Only the pool's registered crew key may call it.
    function sweepCrew(PoolId poolId, address to) external {
        if (msg.sender != crewKeyOf[poolId] || msg.sender == address(0)) revert LaunchHookErrors.NotCrewKey();
        if (to == address(0)) revert LaunchHookErrors.ZeroAddress();
        uint256 amount = _settleCrewSweep(poolId); // effect before interaction
        _payout(poolId, to, amount);
        emit LaunchHookEvents.CrewSwept(poolId, crewEscrowOf(poolId), to, amount);
    }

    /// @notice Protocol sets the buyback vault. The FIRST set is the deploy wiring and takes effect
    ///         at once (nothing can be swept before it: sweepBuyback reverts VaultNotSet). Every
    ///         later call only QUEUES the change behind BUYBACK_VAULT_DELAY (48 hours), during which
    ///         every sweep still pays the current vault and the change is public on-chain (F4).
    function setBuybackVault(address vault) external {
        if (msg.sender != deployOwner) revert LaunchHookErrors.NotAuthorizedToUnpause(); // owner-only
        if (vault == address(0)) revert LaunchHookErrors.ZeroAddress();
        address current = buybackVault;
        // S3-3 (gate round 5): the first set is immediate only while no buyback has accrued.
        if (current == address(0) && !_buybackAccrued) {
            buybackVault = vault;
            emit LaunchHookEvents.BuybackVaultSet(vault);
            return;
        }
        uint64 eta = uint64(block.timestamp) + BUYBACK_VAULT_DELAY;
        pendingBuybackVault = vault;
        pendingBuybackVaultEta = eta;
        emit LaunchHookEvents.BuybackVaultChangeQueued(current, vault, eta);
    }

    /// @notice Apply a queued vault change once its delay has elapsed. Anyone may call it: the
    ///         48-hour window, not the caller, is the protection, and the owner can cancel inside it.
    function executeBuybackVaultChange() external {
        address pending = pendingBuybackVault;
        if (pending == address(0)) revert LaunchHookErrors.NoPendingVault();
        if (block.timestamp < pendingBuybackVaultEta) revert LaunchHookErrors.VaultChangeNotReady();
        buybackVault = pending;
        pendingBuybackVault = address(0);
        pendingBuybackVaultEta = 0;
        emit LaunchHookEvents.BuybackVaultSet(pending);
    }

    /// @notice The owner withdraws a queued vault change before it takes effect.
    function cancelBuybackVaultChange() external {
        if (msg.sender != deployOwner) revert LaunchHookErrors.NotAuthorizedToUnpause(); // owner-only
        address pending = pendingBuybackVault;
        if (pending == address(0)) revert LaunchHookErrors.NoPendingVault();
        pendingBuybackVault = address(0);
        pendingBuybackVaultEta = 0;
        emit LaunchHookEvents.BuybackVaultChangeCancelled(pending);
    }

    function claimableBuyback(PoolId poolId) external view returns (uint256) {
        BucketAccrual storage a = _accrual[poolId];
        return (a.sinkAccrued - a.sinkSwept) / ACC_PRECISION;
    }

    /// @notice Sweep the buyback bucket to the vault. Anyone may trigger it; the value goes only to
    ///         the protocol-set vault.
    function sweepBuyback(PoolId poolId) external {
        address vault = buybackVault;
        if (vault == address(0)) {
            // S3-3: a first vault queued behind the delay holds the escrow; the sweep waits for it.
            if (pendingBuybackVault != address(0)) return;
            revert LaunchHookErrors.VaultNotSet();
        }
        uint256 amount = _settleBuybackSweep(poolId);
        _payout(poolId, vault, amount);
        emit LaunchHookEvents.BuybackSwept(poolId, vault, amount);
    }

    // ========================================================================================
    // VIEWS (ILaunchHook + FeeRouter hooks).
    // ========================================================================================

    function phaseOf(PoolId poolId) external view override returns (Phase) {
        return _launch[poolId].phase;
    }

    function progressOf(PoolId poolId) external view override returns (uint256 quoteRaised, uint256 graduationTarget) {
        Launch storage L = _launch[poolId];
        return (L.quoteRaised, L.graduationTarget);
    }

    function creatorOf(PoolId poolId) external view override returns (address) {
        return _launch[poolId].creator;
    }

    function claimableCreatorFee(PoolId poolId) external view override returns (uint256) {
        BucketAccrual storage a = _accrual[poolId];
        return (a.creatorAccrued - a.creatorClaimed) / ACC_PRECISION;
    }

    function claimableRewards(PoolId poolId, address who, uint256 epochIndex) external view override returns (uint256) {
        // Shares ONE definition with the claim path (FeeRouter._pendingRewardScaled), so this view
        // cannot drift from what settleRewardClaim will actually pay. It previously carried its own
        // copy of the reward math, which was its own copy of the overdraw bug: it would have quoted
        // users a pending balance the contract could not pay. A duplicated computation is a
        // duplicated bug (operator, REWARD_SEMANTIC_RULING).
        return _pendingRewardScaled(_epochs[poolId][epochIndex], who) / ACC_PRECISION;
    }

    /// @inheritdoc ILaunchHook
    function currentEpoch(PoolId poolId) external view override returns (uint256) {
        return _currentEpoch[poolId];
    }

    // --- FeeRouter abstract hooks ---

    function _creatorOf(PoolId poolId) internal view override returns (address) {
        return _launch[poolId].creator;
    }

    function _stakeMultiplierBps(PoolId poolId, address who) internal view override returns (uint256) {
        // Model A: no platform token => neutral 1.0x. Model B reads the time-weighted IHookToken
        // multiplier (security-review NF4: must-stake-through, flash-stake captures nothing).
        if (address(hookToken) == address(0) || !hookToken.isActive()) return BPS_DENOMINATOR;
        return hookToken.stakeMultiplierBps(PoolId.unwrap(poolId), who);
    }

    // ========================================================================================
    // Internal helpers (provisional shapes; several are code-audit seams, flagged in the return).
    // ========================================================================================

    /// @notice The canonical L2 block height. USE THIS, never `block.number`, for anything the
    ///         anti-sniper depends on.
    ///
    /// @dev AMENDED_HANDOFF section 3.4 / section 4 (sourced: research/rh_chain_dev_facts.md).
    ///      On Robinhood Chain (Arbitrum stack) `block.number` is an L1 ESTIMATE that only updates
    ///      periodically. Keying the snipe decay off it makes the decay a staircase roughly 48x
    ///      coarser than designed, and when the estimate jumps to catch up the protection window
    ///      CLOSES EARLY and snipers get in. It fails in the direction that hurts us, which is why
    ///      this is a live bug and not a theoretical one. `ArbSys.arbBlockNumber()` is the real L2
    ///      block height and advances per L2 block.
    ///
    ///      Chain-agnostic by construction (manifest lock: Robinhood first, Base as a fast-follow).
    ///      A staticcall to an address with NO code succeeds with empty returndata under EVM rules,
    ///      so on a non-Arbitrum chain (Base, or the local test EVM) `ok` is true, `ret.length` is 0,
    ///      and we fall through to `block.number`, which is correct THERE because on those chains
    ///      block.number is the real height. We do not hard-require ArbSys, because that would break
    ///      the Base fast-follow and every local test.
    ///
    ///      `virtual` so a test harness can pin the height deterministically.
    function _blockNumber() internal view virtual returns (uint256) {
        (bool ok, bytes memory ret) = ARB_SYS.staticcall(abi.encodeWithSelector(IArbSys.arbBlockNumber.selector));
        if (ok && ret.length >= 32) return abi.decode(ret, (uint256));
        return block.number;
    }

    /// @dev The decaying punitive fee inside the snipe window, else the steady-state fee (spec 1.6).
    ///      Linear decay from snipeStartBps at launchBlock to tradeFeeBps over snipeWindow blocks;
    ///      monotone (invariant 10). Punitive proceeds route to POL via the treasury/POL accrual.
    ///      `snipeWindow` is measured in L2 blocks (see _blockNumber).
    function _currentFeeBps(Launch storage L) internal view returns (uint256) {
        uint256 elapsed = _blockNumber() - L.launchBlock;
        if (elapsed >= L.snipeWindow || L.snipeWindow == 0) return L.tradeFeeBps;
        uint256 extra = L.snipeStartBps - L.tradeFeeBps;
        // remaining fraction of the window, scaled: fee = tradeFee + extra * (1 - elapsed/window)
        uint256 decayed = (extra * (L.snipeWindow - elapsed)) / L.snipeWindow;
        return L.tradeFeeBps + decayed;
    }

    /// @dev The PUNITIVE portion of the current fee (the anti-sniper premium above the steady-state
    ///      tradeFeeBps), applied to `notional`. Zero once the snipe window closes. This portion
    ///      routes to POL (spec 1.6 / invariant 10), the rest of the fee goes to the four-bucket split.
    function _punitivePortion(Launch storage L, uint256 notional, uint256 feeBps) internal view returns (uint256) {
        if (feeBps <= L.tradeFeeBps) return 0; // window closed or no premium
        uint256 premiumBps = feeBps - L.tradeFeeBps;
        return (notional * premiumBps) / BPS_DENOMINATOR;
    }

    /// @dev Enforce the per-wallet buy cap during the snipe window (spec 1.6 / invariant 10).
    ///      OPEN DEFECT, corrected 2026-07-20: this is keyed to `sender`, which v4 sets to the
    ///      caller of PoolManager.swap, so in practice this is a per-ROUTER cap and not a
    ///      per-wallet cap. Honest users sharing a public router share one cap, while a sniper
    ///      with its own unlocking contract gets a private one. The mechanism is currently
    ///      inverted relative to its purpose. Do not describe it as a per-wallet cap.
    function _enforceSnipeCap(PoolId poolId, Launch storage L, address sender, uint256 quoteIn) internal {
        if (_blockNumber() - L.launchBlock >= L.snipeWindow) return; // window closed, no cap
        uint256 cap = (uint256(L.graduationTarget) * L.perWalletCapBps) / BPS_DENOMINATOR;
        uint128 already = _boughtInWindow[poolId][sender];
        if (uint256(already) + quoteIn > cap) revert LaunchHookErrors.PerWalletCapExceeded();
        _boughtInWindow[poolId][sender] = already + uint128(quoteIn);
    }

    /// @notice The block-0 punitive fee, DERIVED from the curve's price multiple k. Never an input.
    ///
    /// @dev OPERATOR RULING 2026-07-16 (item 5): snipeStartBps = 10000 * (1 - 1/k), where k is the
    ///      price multiple from launch to graduation.
    ///
    ///      The logic: a block-0 buyer's edge is exactly the k-fold climb to graduation. Taking
    ///      `1 - 1/k` of their trade leaves them `1/k` of the value, which CANCELS THE EDGE EXACTLY.
    ///      It is not a guessed number and must not be a tunable magic constant, which is why the
    ///      `snipeStartBps` field on LaunchParams is now ignored: a creator setting their own
    ///      block-0 fee could hand their own snipers a free edge, and the params are immutable
    ///      post-init so nothing downstream could correct it.
    ///
    ///      For a linear curve p(s) = basePrice + slope*s, k = p(S)/p(0) = (basePrice + slope*S)/basePrice.
    ///      Computed here as 10000 * (pTerminal - basePrice) / pTerminal, which is algebraically
    ///      10000 * (1 - 1/k) but avoids materializing k and the precision loss of dividing first.
    ///      Both prices are SCALE-scaled and the scale cancels in the ratio.
    ///
    ///      With the current 10/90 derivation, slope*sellable == 18*basePrice, so k == 19 exactly,
    ///      independent of supply, target and the POL reserve, giving 10000*18/19 = 9473 bps. If the
    ///      10/90 split is ever retuned, k moves with it and this follows automatically.
    ///
    ///      `sellableSupply` is the graduation cursor (the end of the range the curve actually sells
    ///      over), NOT `curveSupply`. Those diverged when the POL curve reserve landed.
    function _deriveSnipeStartBps(uint256 basePrice, uint256 slope, uint256 sellableSupply)
        internal
        pure
        returns (uint256)
    {
        if (basePrice == 0) return BPS_DENOMINATOR - 1; // degenerate curve: maximally punitive, fail-safe
        uint256 pTerminal = basePrice + slope * sellableSupply;
        // k <= 1 (no climb) means there is no sniper edge to cancel; fall back to no punitive start.
        if (pTerminal <= basePrice) return 0;
        return (BPS_DENOMINATOR * (pTerminal - basePrice)) / pTerminal;
    }

    /// @dev Derivation of a linear curve (basePrice, slope) that raises `graduationTarget` quote over
    ///      the SELLABLE portion of `curveSupply` (see POL_RESERVE_BPS). The quadratic (slope) term
    ///      carries ~90% of the raise and the linear (basePrice) term the rest, so
    ///      area == basePrice*sellable + slope*sellable^2/2 == target*SCALE.
    ///
    ///      CHANGED 2026-07-18 (the POL curve reserve). Previously this solved over the WHOLE
    ///      `curveSupply`, so `targetCursor == curveSupply`: a launch that reached the target had sold
    ///      every token it had, `_remainingCurveInventory` returned 0, and the graduated pool opened
    ///      with zero POL. Solving over `sellable` instead leaves POL_RESERVE_BPS of the supply unsold
    ///      at the graduation cursor, which is the token side the flip pairs against the escrowed
    ///      quote.
    ///
    ///      CHANGED 2026-07-20 (the slope-flooring fix). `slope` is a small integer at realistic
    ///      supply: it is (18*targetScaled)/(10*S^2) and S is in token-wei, so S^2 is enormous and the
    ///      integer floor is coarse. Previously basePrice was a FIXED 10% (targetScaled/(10*S)),
    ///      independent of that flooring, so the coarse slope under-raised on the quadratic term and
    ///      the graduation cursor walked PAST the sellable supply to recover the deficit. At a 1e9
    ///      supply (the common launch size) that dragged the effective POL reserve below the balance
    ///      point R=(k+1)/(3k+1), where the escrowed quote strands as hook-held claims with no
    ///      withdrawal path. The fix: solve basePrice as the EXACT remainder the floored slope did not
    ///      cover, so costToBuy(0, S) == target for ANY slope and the cursor lands on the sellable
    ///      supply exactly, reserve == POL_RESERVE_BPS exactly. At well-conditioned shapes
    ///      slope*S^2/2 ~= 0.9*targetScaled, so basePrice ~= targetScaled/(10*S) and k stays 19; the
    ///      correction only moves the number where the old derivation was already wrong.
    ///
    ///      WHAT THIS DOES NOT CHANGE: the QUOTE it takes to graduate. The integral over the sellable
    ///      range still equals `graduationTarget` exactly (now MORE exactly), so the same amount of
    ///      ETH graduates a token; it simply buys fewer tokens.
    function _deriveCurve(uint128 curveSupply, uint96 graduationTarget)
        internal
        pure
        returns (uint256 basePrice, uint256 slope)
    {
        uint256 S = _sellableSupply(curveSupply);
        // Dust supply: no sellable range to solve over. Fail-safe (was a bare EVM div-by-zero panic).
        if (S == 0) revert LaunchHookErrors.InvalidCurveParams();
        uint256 targetScaled = uint256(graduationTarget) * BondingCurve.SCALE;
        // slope term contributes ~90% of the raise: slope*S^2/2 == 9*targetScaled/10, floored.
        slope = (2 * 9 * targetScaled) / (10 * S * S);
        // Fail-safe: a zero slope is a FLAT curve. No price discovery, and _deriveSnipeStartBps then
        // returns 0, silently disabling the anti-sniper fee for the whole launch. Reject the params at
        // init rather than deploy a degenerate launch that can never be repriced (spec 3.1: no setter).
        // F7 (round 4, option B, a pinned known limit): the floor binds when
        // 18 * target * 1e36 < 10 * S^2, so the smallest priceable target is 10*S^2 / 1.8e37 quote-wei.
        // At a 1,000,000-token supply (S = 6.5e23) that is about 234,723 whole units of a 6-decimal
        // quote, above the 100,000 pool cap. Refused by name so a frontend can tell the creator to
        // lower the supply, never a generic InvalidCurveParams.
        if (slope == 0) revert LaunchHookErrors.CurveSlopeRoundsToZero();
        // basePrice is the EXACT remainder, computed from the floored slope, NOT a fixed 10%. Grouped
        // (slope*S*S)/2 identically to costToBuy's quad term so the two agree to the wei. slope is
        // floored, so slope*S^2/2 <= 0.9*targetScaled: the subtraction never underflows and
        // basePrice >= 0.1*targetScaled/S > 0, so invariant L2 (basePrice != 0) holds by construction.
        basePrice = (targetScaled - (slope * S * S) / 2) / S;
    }

    /// @notice The portion of `curveSupply` the bonding curve is allowed to sell before graduation.
    ///         The complement (POL_RESERVE_BPS) is the POL token reserve the flip seeds with.
    /// @dev The curve is solved over THIS quantity, not over `curveSupply`, so the graduation cursor
    ///      lands here and `_remainingCurveInventory` returns the reserve at the flip.
    function _sellableSupply(uint128 curveSupply) internal pure returns (uint256) {
        return (uint256(curveSupply) * (BPS_DENOMINATOR - POL_RESERVE_BPS)) / BPS_DENOMINATOR;
    }

    /// @dev Remaining curve inventory to pair as POL at graduation (curveSupply - tokensSold, minus
    ///      any disclosed pre-mint already counted). Provisional shape.
    function _remainingCurveInventory(Launch storage L) internal view returns (uint256) {
        // ITEM 3: read the STORED curveSupply. The previous draft inferred it from targetCursor,
        // which is a different quantity (the cursor at which the raise hits the target) and drifts
        // from the real supply under rounding.
        return uint256(L.curveSupply) > L.tokensSold ? uint256(L.curveSupply) - L.tokensSold : 0;
    }

    // --- POL-seed math + settlement (SEAMs: need the v4 checkout + periphery math lib) ---

    /// @dev The curve terminal sqrtPriceX96 (H2 / invariant 5): the price the AMM must open at so it
    ///      equals the curve's marginal price at the graduation cursor. provisional authored:
    ///      v4 sqrtPriceX96 == sqrt(price_ratio) * 2^96, where price_ratio is token1-per-token0 in
    ///      the pool's sorted orientation. We compute the ratio at 1e18 fixed point from the curve's
    ///      basePrice/slope (which are already 1e18-scaled quote-wei per token), then
    ///      sqrtPriceX96 = sqrt(ratioX18 * 2^192 / 1e18). Using the Babylonian sqrt from BondingCurve.
    ///
    ///      REVIEW POINT (not a bare revert, but the audit must verify): (1) the ORIENTATION,
    ///      whether the token is currency0 or currency1 decides whether we use the ratio or its
    ///      inverse; (2) sub-1 price PRECISION, marginalPrice de-scales, so for prices below 1 wei
    ///      per token the 1e18 fixed-point path above preserves precision the de-scaled int would
    ///      lose. Both are authored to a reasonable initial implementation here and flagged for the audit.
    /// @dev THE X96 BOUNDARY. This is the one seam where Q64.96 is allowed to exist, per the
    ///      operator ruling (item 2): the curve's own math stays in SIGMA = 1e36 decimal fixed point,
    ///      and we convert to Uniswap's sqrtPriceX96 HERE and nowhere else. X96 must not leak inward.
    ///
    ///      The terminal price is COMPUTED from the curve (basePrice + slope*targetCursor), never
    ///      read from a stored field. That is what makes invariant 5 (AMM opening == curve terminal
    ///      price) meaningful rather than self-confirming, and it is why `marginalPrice` was deleted
    ///      (ruling item 4) instead of being called here.
    function _curveTerminalSqrtPriceX96(Launch storage L, PoolKey calldata key) internal view returns (uint160) {
        // ratioX36 = basePrice + slope * targetCursor, in SIGMA(1e36)-scaled quote-wei per token.
        uint256 ratioX36 = L.basePrice + L.slope * uint256(L.targetCursor);
        // ORIENTATION (was a flagged review point, now resolved): v4's sqrtPriceX96 always encodes
        // amount1-per-amount0 in the pool's SORTED order. The curve ratio is quote-per-token, so it
        // is the pool price only when the launch token is currency0; when the token is currency1 the
        // pool price is its RECIPROCAL. Inverting in the 1e36 domain (before the sqrt) keeps the
        // precision where it matters and confines Q64.96 to this one seam, per the operator ruling.
        uint256 inner = (Currency.unwrap(key.currency0) == L.token)
            ? (ratioX36 << 96) / BondingCurve.SCALE
            : (BondingCurve.SCALE << 96) / ratioX36;
        // sqrtPriceX96 = sqrt(price * 2^192). The shift is split so the intermediate stays < 2^256.
        return uint160(BondingCurve.sqrt(inner << 96));
    }

    /// @notice GRADUATION SEAM (POL seed at the terminal price / invariant 5). The full-range
    ///         liquidity a hook-owned position must carry to hold (amount0, amount1) when the pool
    ///         sits at the curve terminal price.
    /// @dev REVIEW-CRITICAL. Authored 2026-07-17 (the hold lifted once the curve landed a real
    ///      nonzero slope + terminal price). Uses v4 periphery LiquidityAmounts.getLiquidityForAmounts
    ///      over the full-range sqrt bounds; positive delta == add. getLiquidityForAmounts takes the
    ///      MIN of the two single-sided liquidities, so the position never claims more of either
    ///      currency than the hook actually seeds (a POL seed can only UNDER-commit, never mint value
    ///      it does not hold; conservation-safe). The (amount0, amount1) are already mapped to the
    ///      pool's sorted currency order by the caller (_seedPOL).
    /// @dev AUDIT REVIEW POINT: at the exact terminal price the pool opens at, a full-range position
    ///      needs both sides in the curve-implied ratio; any rounding leaves a sub-unit of one side
    ///      unused in the hook, which is escrow, not a leak (it stays non-custodial, consumed by no
    ///      admin path). The audit should confirm the ratio (amount0/amount1) matches the terminal
    ///      price so neither side is materially stranded.
    function _polLiquidityDelta(
        uint160 sqrtPriceX96,
        int24 tickLower,
        int24 tickUpper,
        uint256 amount0,
        uint256 amount1
    ) internal view returns (int256) {
        // Delegates to the DEPLOYED POLMath library (keeps the LiquidityAmounts/FullMath bytecode out
        // of this hook so it stays under EIP-170; see POLMath).
        uint128 liquidity = POLMath.polLiquidity(sqrtPriceX96, tickLower, tickUpper, amount0, amount1);
        return int256(uint256(liquidity)); // positive liquidityDelta == add liquidity to the pool
    }

    /// @notice GRADUATION SEAM (graduate-in-place settlement / invariant 3, L1). Settle the currency
    ///         deltas the POL add owes so the swap's unlock callback nets to zero; v4 reverts the whole
    ///         crossing swap otherwise, which preserves flip atomicity by construction.
    /// @dev REVIEW-CRITICAL. Authored 2026-07-17. Adding liquidity produces NEGATIVE deltas (the
    ///      hook owes the pool both sides). Each owed side is settled from what the hook already holds:
    ///        - the TOKEN side was minted to the hook in _seedPOL, so it settles as a REAL transfer
    ///          into the PoolManager (burn == false);
    ///        - the QUOTE side is the escrow the hook accrued over the bonding phase, held as v4
    ///          ERC-6909 claim balances, so it settles by BURNING those claims (burn == true).
    ///      A positive delta (pool owes the hook) is not expected for a pure add, but is taken as
    ///      claims for completeness rather than left unsettled. NON-CUSTODY (inv.6/24): value moves
    ///      FROM the hook INTO the pool as liquidity; there is no path that moves it back out to any
    ///      admin, and the position salt binds it to the hook.
    ///
    ///      DEPENDENCY (flagged, not hidden): the QUOTE-side settle burns claim balances the hook only
    ///      holds if the bonding swap path settled the quote into the hook as claims. That bonding
    ///      settlement is the separate review-critical "author fresh" completion (see CURRENT_STATE.md /
    ///      docs/ARCHITECTURE.md §7). This function is the correct terminal shape; it is exercised
    ///      end-to-end only once that upstream settlement lands.
    function _settlePOLDeltas(PoolKey calldata key, Launch storage L, BalanceDelta callerDelta) internal {
        bool tokenIsCurrency0 = (Currency.unwrap(key.currency0) == L.token);
        int128 d0 = callerDelta.amount0();
        int128 d1 = callerDelta.amount1();

        // currency0 side
        if (d0 < 0) {
            uint256 owed0 = uint256(uint128(-d0));
            // TOKEN side: claims-first, then mint the shortfall. QUOTE side: burn the bonding escrow.
            if (tokenIsCurrency0) _settleTokenSide(key.currency0, L.token, owed0);
            else key.currency0.settle(poolManager, address(this), owed0, true);
        } else if (d0 > 0) {
            key.currency0.take(poolManager, address(this), uint256(uint128(d0)), true);
        }

        // currency1 side
        if (d1 < 0) {
            uint256 owed1 = uint256(uint128(-d1));
            if (tokenIsCurrency0) key.currency1.settle(poolManager, address(this), owed1, true);
            else _settleTokenSide(key.currency1, L.token, owed1);
        } else if (d1 > 0) {
            key.currency1.take(poolManager, address(this), uint256(uint128(d1)), true);
        }
    }

    /// @notice Pay `amount` of the launch-token side into the PoolManager, sourcing it from the
    ///         hook's ERC-6909 claim balance FIRST and minting only the shortfall.
    /// @dev REVIEW-CRITICAL (this is the supply-conservation hinge of the fresh settlement).
    ///      The claim balance is exactly the curve inventory previous sellers handed back, so
    ///      spending it before minting is what keeps
    ///          totalSupply == tokensSold + heldClaims + disclosed pre-mint
    ///      true after every buy, sell and at the flip. Minting first and letting claims pile up
    ///      would inflate supply past the curve's backing on any buy/sell round trip (invariant 2).
    ///      Minted tokens settle as a REAL transfer into the PoolManager (burn == false); reclaimed
    ///      inventory settles by BURNING the claims (burn == true).
    function _settleTokenSide(Currency tokenCur, address token, uint256 amount) internal {
        if (amount == 0) return;
        uint256 held = poolManager.balanceOf(address(this), tokenCur.toId());
        uint256 fromClaims = held < amount ? held : amount;
        if (fromClaims != 0) tokenCur.settle(poolManager, address(this), fromClaims, true);
        uint256 shortfall = amount - fromClaims;
        if (shortfall != 0) {
            LaunchToken(token).mint(address(this), shortfall);
            tokenCur.settle(poolManager, address(this), shortfall, false);
        }
    }

    // --- swap-direction + amount decode (thin, authored against SwapParams) ---

    /// @dev Buy vs sell from the swap direction and the pool's currency orientation. A BUY moves
    ///      quote -> token (advances the curve); a SELL moves token -> quote (burns the cursor).
    ///      SEAM (thin): the exact zeroForOne <-> (quote,token) mapping depends on which of
    ///      currency0/currency1 is the quote for this pool (sorted at init). The SHAPE is authored;
    ///      the orientation lookup against key.currency0 is the seam.
    function _isBuy(Launch storage L, PoolKey calldata key, SwapParams calldata params) internal view returns (bool) {
        // The token is L.token; the quote is the other currency. A buy spends quote for the token.
        bool tokenIsCurrency0 = (Currency.unwrap(key.currency0) == L.token);
        // zeroForOne == swapping currency0 -> currency1. Buy == spending quote, i.e. NOT spending the
        // token side. If token is currency1, then buying means zeroForOne (quote=c0 in -> token=c1).
        return tokenIsCurrency0 ? !params.zeroForOne : params.zeroForOne;
    }

    /// @dev abs(amountSpecified) for exact-input swaps. Provisional: exact-input path (the pump.fun
    ///      UX). Exact-output support is a follow-on. amountSpecified is negative for exact-input in v4.
    function _absSpecified(SwapParams calldata params) internal pure returns (uint256) {
        int256 a = params.amountSpecified;
        return a < 0 ? uint256(-a) : uint256(a);
    }

    /// @notice The hook's fee on a graduated swap, charged on the swap's INPUT before the AMM sees
    ///         it. AUTHORED (was a bare revert): this is the graduated-swap fee COLLECTION mechanism.
    /// @dev REVIEW-CRITICAL (the always-on splitter's only input). Design notes:
    ///      - It is a HOOK fee, not the v4 LP fee. An LP fee would pay the pool's liquidity
    ///        providers, and the hook's POL is one of them, so routing the give-back through the LP
    ///        fee would silently hand the participation and creator buckets to LPs. The hook takes
    ///        its cut off the input via beforeSwapReturnDelta and leaves the pool's own lpFee at 0.
    ///      - SCOPE, stated plainly: charged only on an EXACT-INPUT swap whose input is the QUOTE
    ///        (a graduated buy). Model A recycles fees in one asset; charging a token-in sell would
    ///        accrue launch-token wei into buckets denominated in quote and make the four-bucket
    ///        conservation identity meaningless. Skimming the quote OUT of a sell needs
    ///        afterSwapReturnDelta, which this hook deliberately does not request (least privilege),
    ///        so post-graduation SELLS currently pay no hook fee. Named, not hidden.
    /// @dev S3-1: the graduated fee on a crossing buy's overflow `x` and the exact quote the AMM leg
    ///      will take. If the seeded pool can absorb x minus the 1.00% fee before the swapper's price
    ///      limit, the fee is 1.00% of x (the ordinary exact-input rule). Otherwise the AMM takes
    ///      exactly its capacity c to the limit, the fee is grossed up on c only, and the unfilled
    ///      remainder never leaves the swapper. A capacity misread fails closed in _afterSwap.
    function _crossingOverflowFee(PoolKey calldata key, SwapParams calldata params, uint256 x)
        internal
        view
        returns (uint256 g, uint256 ammSpec)
    {
        if (x == 0) return (0, 0);
        uint256 gFull = (x * GRADUATED_FEE_BPS) / BPS_DENOMINATOR;
        uint256 cap = _ammCapacity(key, params, x);
        if (x - gFull <= cap) return (gFull, x - gFull);
        g = cap == 0 ? 0 : _grossUpFee(cap);
        return (g, cap);
    }

    /// @dev Quote the freshly seeded full-range POL position takes, exact-input, from the current
    ///      price to the swapper's limit (clamped to the usable tick bound), at the pool's own swap
    ///      fee. One SwapMath step: liquidity is constant across a full-range position.
    function _ammCapacity(PoolKey calldata key, SwapParams calldata params, uint256 x) internal view returns (uint256) {
        PoolId id = key.toId();
        (uint160 p,, uint24 protocolFee, uint24 lpFee) = StateLibrary.getSlot0(poolManager, id);
        uint128 liq = StateLibrary.getLiquidity(poolManager, id);
        bool z = params.zeroForOne;
        uint160 bound = z
            ? TickMath.getSqrtPriceAtTick(TickMath.minUsableTick(key.tickSpacing))
            : TickMath.getSqrtPriceAtTick(TickMath.maxUsableTick(key.tickSpacing));
        uint160 lim = params.sqrtPriceLimitX96;
        uint160 target = z ? (lim > bound ? lim : bound) : (lim < bound ? lim : bound);
        if (z ? target >= p : target <= p) return 0;
        uint16 pf = z ? protocolFee.getZeroForOneFee() : protocolFee.getOneForZeroFee();
        uint24 swapFee = pf == 0 ? lpFee : pf.calculateSwapFee(lpFee);
        (, uint256 amtIn,, uint256 feeAmt) = SwapMath.computeSwapStep(p, target, liq, -int256(x), swapFee);
        return amtIn + feeAmt;
    }

    function _graduatedFee(Launch storage L, PoolKey calldata key, SwapParams calldata params)
        internal
        view
        returns (uint256)
    {
        // Gate round 1: only the BEFORE-side cases are priced here, both on the specified QUOTE amount.
        //   exact-input buy  (specified = quote in)  -> fee off the input
        //   exact-output sell (specified = quote out) -> the AMM is asked for out + fee, fee kept
        // The other two (exact-input sell, exact-output buy) are charged in _afterSwap.
        bool buy = _isBuy(L, key, params);
        if (params.amountSpecified < 0 && buy) {
            return (uint256(-params.amountSpecified) * GRADUATED_FEE_BPS) / BPS_DENOMINATOR;
        }
        if (params.amountSpecified > 0 && !buy) {
            // exact-output sell: the swapper receives the specified amount NET, so the fee is
            // grossed up to exactly 1.00% of the gross the AMM pays out (F6).
            return _grossUpFee(uint256(params.amountSpecified));
        }
        return 0;
    }

    /// @dev The fee f such that f is 1.00% of (net + f): f = net * 100 / 9900, rounded UP, so the
    ///      rate on the gross is never under 1.00% and a nonzero exact-output trade never pays zero.
    ///      The round-up adds under 1 wei of fee.
    function _grossUpFee(uint256 net) internal pure returns (uint256) {
        uint256 d = BPS_DENOMINATOR - GRADUATED_FEE_BPS;
        return (net * GRADUATED_FEE_BPS + d - 1) / d;
    }
}
