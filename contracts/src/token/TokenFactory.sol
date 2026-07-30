// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {LPFeeLibrary} from "v4-core/libraries/LPFeeLibrary.sol";

import {LaunchToken} from "./LaunchToken.sol";
import {ReputationRegistry} from "../reputation/ReputationRegistry.sol";
import {ILaunchHook} from "../interfaces/ILaunchHook.sol";
import {LaunchHookErrors} from "../interfaces/Errors.sol";
import {LaunchHookEvents} from "../interfaces/Events.sol";

/// @title TokenFactory
/// @notice One-call launch (spec 1.1): CREATE2-clone the token, initialize the dynamic-fee v4
///         pool with the LaunchHook attached, register curve + anti-sniper + split params on the
///         hook (which becomes sole minter), and collect the creation fee.
/// @dev REVIEW-CRITICAL boundary (registration atomicity). G12: the clone is OZ `Clones`
///      (EIP-1167) and the token is OZ ERC20; the factory writes only the orchestration glue.
///
///      Non-custody (spec 3): the factory holds no launch funds beyond the flat creation fee it
///      forwards to the treasury; it has no path into curve reserves or POL.
contract TokenFactory {
    using PoolIdLibrary for PoolKey;

    /// @notice The v4 PoolManager (Robinhood Chain target 0x8366a3...; code chain-agnostic, the
    ///         address is a deploy-time constructor arg, never hard-coded here).
    IPoolManager public immutable poolManager;

    /// @notice The LaunchHook singleton (one deployment serves all launches, spec 1.1).
    ILaunchHook public immutable hook;

    /// @notice The LaunchToken implementation (EIP-1167 clone target).
    address public immutable tokenImplementation;

    /// @notice Flat creation fee per launch, in the quote asset (PROPOSED, operator signs).
    uint256 public immutable creationFee;

    /// @notice Treasury that receives the creation fee (a pull recipient; no fund authority).
    address public immutable treasury;

    /// @notice The durable reputation graph. This factory is its SOLE writer.
    /// @dev Deployed by this constructor rather than passed in, which is what makes the sole-writer
    ///      constraint structural: the registry's `factory` immutable is bound to this contract at
    ///      the moment it exists, so there is no window in which it points anywhere else and no
    ///      call that could re-point it. It also keeps the operator's broadcast to a single script
    ///      run, with no address to thread between two deploys and get wrong.
    ReputationRegistry public immutable registry;

    /// @notice The dynamic-fee sentinel so the hook controls the fee (four-bucket split path).
    ///         v4 LPFeeLibrary.DYNAMIC_FEE_FLAG. Read from the library rather than hard-coded.
    uint24 internal constant DYNAMIC_FEE = LPFeeLibrary.DYNAMIC_FEE_FLAG;

    constructor(
        IPoolManager _poolManager,
        ILaunchHook _hook,
        address _tokenImplementation,
        uint256 _creationFee,
        address _treasury
    ) {
        if (
            address(_poolManager) == address(0) || address(_hook) == address(0) || _tokenImplementation == address(0)
                || _treasury == address(0)
        ) revert LaunchHookErrors.ZeroAddress();
        poolManager = _poolManager;
        hook = _hook;
        tokenImplementation = _tokenImplementation;
        creationFee = _creationFee;
        treasury = _treasury;
        registry = new ReputationRegistry(address(this));
    }

    /// @notice Bind the caller to a referrer, first-touch and non-rebindable.
    /// @dev The registry takes `TokenFactory` as its only writer, so the bind is routed here rather
    ///      than called on the registry directly. NF6 (no front-run) survives the indirection intact:
    ///      this passes `msg.sender` as the referred party and nothing else, so the referrer value
    ///      still travels in the referred user's own signed transaction and a third party calling
    ///      this binds only THEIR OWN referrer. This function is pure pass-through and holds no
    ///      discretion of its own.
    ///
    ///      It does NOT pay. Binding a referrer earns no fee, no accrual, and no share of any
    ///      bucket; nothing on any value path reads `referrerOf`.
    function bindReferrer(address referrer) external {
        registry.bindReferrer(msg.sender, referrer);
    }

    /// @notice Launch a new token in a single transaction.
    /// @dev Steps, all in one call (spec 1.1):
    ///      1. Validate params (fail-safe defaults: bucketBps sum, target, allocation bounds).
    ///      2. CREATE2-clone the token deterministically (salt = keccak(creator, name, symbol)).
    ///      3. Initialize the clone with the hook as sole minter.
    ///      4. Build the dynamic-fee PoolKey with the hook attached, initialize the v4 pool.
    ///      5. Register the launch params on the hook (which snapshots them immutably, spec 3.1).
    ///      6. Collect the flat creation fee to the treasury.
    ///      The pause-new-launches circuit breaker (spec 3.3) is enforced on the hook side in
    ///      registerLaunch / beforeInitialize, so a paused protocol reverts here without touching
    ///      any existing launch.
    /// @param quoteCurrency the quote side of the pair (ETH/USDC under Model A)
    /// @param name token name
    /// @param symbol token symbol
    /// @param params the immutable-per-launch config (creator, target, curve, anti-sniper, split)
    /// @return token the deployed clone address
    /// @return poolId the PoolId that carries this launch for life
    function launch(
        Currency quoteCurrency,
        string calldata name,
        string calldata symbol,
        ILaunchHook.LaunchParams calldata params
    ) external payable returns (address token, PoolId poolId) {
        _validate(params);

        // --- 2 + 3: deterministic clone + init (sole minter = hook) ---
        bytes32 salt = keccak256(abi.encode(params.creator, name, symbol));
        token = Clones.cloneDeterministic(tokenImplementation, salt);
        LaunchToken(token).initialize(name, symbol, address(hook));

        // --- 4: dynamic-fee pool key with the hook attached, sorted currencies ---
        PoolKey memory key = _buildKey(quoteCurrency, Currency.wrap(token));
        poolId = key.toId();

        // --- 5: register the launch on the hook (snapshots params immutably) ---
        // ORDER IS LOAD-BEARING (changed 2026-07-18): registration now runs BEFORE initialization,
        // because it returns the curve's terminal marginal price and the pool must be initialized AT
        // that price. H2 / invariant 5: during bonding the pool never trades on its own AMM (the hook
        // consumes every bonding swap in full, so v4 receives amountToSwap == 0 and Pool.swap
        // early-returns without touching slot0) and external LPing is locked, so slot0 sits untouched
        // from creation until the flip. Initializing at the terminal price therefore makes "AMM
        // opening price == curve terminal price" true by construction, with no price-moving machinery
        // inside the review-critical flip. registerLaunch has no dependency on the pool existing, and
        // the hook's beforeInitialize pause gate still runs on the initialize below.
        uint160 terminalSqrtPriceX96 = hook.registerLaunch(key, token, params);
        poolManager.initialize(key, terminalSqrtPriceX96);

        // Record the launch in the durable graph. This is the write that ages ACROSS launches and
        // across hook versions, which is the reason the registry is its own contract. It is a
        // status counter only: nothing reads it on a fee, trade, or accrual path.
        registry.recordLaunch(params.creator);

        // --- 6: collect the flat creation fee (native path shown; ERC20 quote uses transferFrom) ---
        if (creationFee > 0) {
            require(msg.value >= creationFee, "factory: creation fee");
            (bool ok,) = treasury.call{value: creationFee}("");
            require(ok, "factory: fee xfer");
            // Refund any overpayment to the caller (no custody of surplus).
            if (msg.value > creationFee) {
                (bool r,) = msg.sender.call{value: msg.value - creationFee}("");
                require(r, "factory: refund");
            }
        }

        emit LaunchHookEvents.LaunchInitialized(
            poolId, token, params.creator, params.graduationTarget, params.creatorAllocationBps
        );
    }

    /// @notice The deterministic clone address for a would-be launch (UI preflight; no state).
    function predictToken(address creator, string calldata name, string calldata symbol)
        external
        view
        returns (address)
    {
        bytes32 salt = keccak256(abi.encode(creator, name, symbol));
        return Clones.predictDeterministicAddress(tokenImplementation, salt, address(this));
    }

    // ----------------------------------------------------------------------------------------
    // Internal
    // ----------------------------------------------------------------------------------------

    /// @dev Fail-safe validation of the immutable params (Security Engineering: fail-safe defaults).
    function _validate(ILaunchHook.LaunchParams calldata p) internal pure {
        if (p.creator == address(0)) revert LaunchHookErrors.ZeroAddress();
        if (p.graduationTarget == 0) revert LaunchHookErrors.InvalidGraduationTarget();
        if (p.curveSupply == 0) revert LaunchHookErrors.InvalidCurveParams();
        if (p.creatorAllocationBps > 1_000) revert LaunchHookErrors.InvalidCreatorAllocation(); // <=10% cap
        uint256 sum = uint256(p.bucketBps[0]) + p.bucketBps[1] + p.bucketBps[2] + p.bucketBps[3];
        if (sum != 10_000) revert LaunchHookErrors.InvalidBucketSplit();
    }

    /// @dev Build a canonical dynamic-fee PoolKey with currencies sorted (v4 requires c0 < c1).
    function _buildKey(Currency a, Currency b) internal view returns (PoolKey memory key) {
        (Currency c0, Currency c1) = Currency.unwrap(a) < Currency.unwrap(b) ? (a, b) : (b, a);
        key = PoolKey({
            currency0: c0,
            currency1: c1,
            fee: DYNAMIC_FEE, // hook controls the fee => the four-bucket split path
            tickSpacing: 60, // provisional default; a curve-priced pool's tick spacing is minor
            hooks: IHooks(address(hook))
        });
    }
}
