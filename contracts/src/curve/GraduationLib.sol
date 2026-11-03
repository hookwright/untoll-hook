// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "v4-core/types/BalanceDelta.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {StateLibrary} from "v4-core/libraries/StateLibrary.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/types/PoolOperation.sol";
import {CurrencySettler} from "uniswap-hooks/utils/CurrencySettler.sol";
import {TransientSlot} from "@openzeppelin/contracts/utils/TransientSlot.sol";
import {ILaunchHook} from "../interfaces/ILaunchHook.sol";
import {LaunchHookEvents} from "../interfaces/Events.sol";
import {LaunchHookErrors} from "../interfaces/Errors.sol";
import {LaunchToken} from "../token/LaunchToken.sol";
import {Launch} from "../types/Launch.sol";
import {POLMath} from "./POLMath.sol";
import {LaunchMath} from "./LaunchMath.sol";

/// @title GraduationLib
/// @notice The flip (steps b through f of LaunchHook._graduate), the POL seed and its settlement,
///         moved out of LaunchHook in round 6b (EIP-170). Bodies are verbatim from the hook; see the
///         REVIEW-CRITICAL notes on those functions in LaunchHook.sol at d5b0a87.
/// @dev Called by DELEGATECALL (external library functions, linked at deploy). So address(this),
///      msg.sender, the storage the `Launch storage` pointer resolves into, the transient insideFlip
///      slot, and the emitter of every event are the hook's own, exactly as before. The hook's
///      `poolManager` is an immutable, which does not exist in this code, so it is passed in.
library GraduationLib {
    using BalanceDeltaLibrary for BalanceDelta;
    using CurrencySettler for Currency;
    using PoolIdLibrary for PoolKey;

    /// @dev THE ONE DECLARATION of the five transient slot keys (round 7, LOW-2). LaunchHook aliases
    ///      these constants and declares no literal of its own, so the two can never split.
    bytes32 internal constant INSIDE_FLIP_SLOT = keccak256("untoll.launchhook.transient.insideFlip");

    bytes32 internal constant SPLIT_LOCK_SLOT = keccak256("untoll.launchhook.transient.splitLock");
    bytes32 internal constant GRAD_FEE_SLOT = keccak256("untoll.launchhook.transient.gradFee");
    bytes32 internal constant GRAD_SWAP_SLOT = keccak256("untoll.launchhook.transient.gradSwap");
    bytes32 internal constant CROSS_SPEC_SLOT = keccak256("untoll.launchhook.transient.crossSpec");
    /// @dev MUST equal LaunchHook.GRADUATED_FEE_BPS and FeeRouter.BPS_DENOMINATOR.
    uint256 internal constant GRADUATED_FEE_BPS = 100;
    uint256 internal constant BPS_DENOMINATOR = 10_000;

    /// @notice LaunchHook._afterSwap, Graduated branch up to (not including) the split accrual,
    ///         moved verbatim in round 6c (EIP-170). Runs by DELEGATECALL over the hook's storage and
    ///         transient storage, so address(this), every revert selector and the take are the hook's.
    ///         Order: steady-state lock check and set, read and clear the collected fee, the S3-1
    ///         crossing fill check, the before-side full-fill check, the after-side fee take. The hook
    ///         then accrues the returned fee and clears the lock, same order as before.
    function graduatedAfterSwap(
        IPoolManager poolManager,
        Launch storage L,
        PoolKey calldata key,
        SwapParams calldata params,
        BalanceDelta delta
    ) external returns (uint256 fee, int128 afterFee) {
        if (TransientSlot.tload(TransientSlot.asBoolean(SPLIT_LOCK_SLOT))) {
            revert LaunchHookErrors.ReentrantSteadyState();
        }
        TransientSlot.tstore(TransientSlot.asBoolean(SPLIT_LOCK_SLOT), true);
        fee = TransientSlot.tload(TransientSlot.asUint256(GRAD_FEE_SLOT));
        TransientSlot.tstore(TransientSlot.asUint256(GRAD_FEE_SLOT), 0);
        bool quoteIs0 = Currency.unwrap(key.currency0) == L.quoteCurrency;
        int128 q = quoteIs0 ? delta.amount0() : delta.amount1();
        uint256 quoteAbs = q < 0 ? uint256(uint128(-q)) : uint256(uint128(q));
        uint256 cs = TransientSlot.tload(TransientSlot.asUint256(CROSS_SPEC_SLOT));
        if (cs != 0) {
            // S3-1: the crossing swap's overflow leg must have filled exactly what beforeSwap charged for.
            TransientSlot.tstore(TransientSlot.asUint256(CROSS_SPEC_SLOT), 0);
            if (quoteAbs != cs - 1) revert LaunchHookErrors.GraduatedPartialFill();
        }
        bytes32 gs = GRAD_SWAP_SLOT;
        bool gradSwap;
        assembly ("memory-safe") {
            gradSwap := tload(gs)
        }
        if (gradSwap) {
            assembly ("memory-safe") {
                tstore(gs, 0)
            }
            bool exactIn = params.amountSpecified < 0;
            // Same orientation rule as LaunchHook._isBuy.
            bool buy = (Currency.unwrap(key.currency0) == L.token) ? !params.zeroForOne : params.zeroForOne;
            if (exactIn == buy && fee > 0) {
                // Round 4: a before-side swap must fill in full: raw AMM quote leg == specified -/+ fee.
                uint256 spec = exactIn ? uint256(-params.amountSpecified) - fee : uint256(params.amountSpecified) + fee;
                if (quoteAbs != spec) revert LaunchHookErrors.GraduatedPartialFill();
            }
            if (exactIn != buy) {
                // exact-input sell: 1.00% of the gross quote out. exact-output buy: grossed up so the
                // fee is exactly 1.00% of the total paid, rounded UP (F6, same as LaunchHook._grossUpFee).
                uint256 d = BPS_DENOMINATOR - GRADUATED_FEE_BPS;
                uint256 f = buy ? (quoteAbs * GRADUATED_FEE_BPS + d - 1) / d : (quoteAbs * GRADUATED_FEE_BPS) / BPS_DENOMINATOR;
                if (f > 0) {
                    Currency.wrap(L.quoteCurrency).take(poolManager, address(this), f, true);
                    afterFee = int128(uint128(f));
                    fee += f;
                }
            }
        }
    }

    /// @notice LaunchHook._crossingOverflowFee plus _ammCapacity, moved verbatim in round 6c (EIP-170).
    ///         S3-1: the graduated fee on a crossing buy's overflow x and the exact quote the AMM leg
    ///         takes. Fits before the limit: 1.00% of x. Else the AMM takes its capacity c, the fee is
    ///         grossed up on c (rounded UP, F6), and the remainder never leaves the swapper.
    function crossingOverflowFee(IPoolManager poolManager, PoolKey calldata key, SwapParams calldata params, uint256 x)
        external
        view
        returns (uint256 g, uint256 ammSpec)
    {
        if (x == 0) return (0, 0);
        uint256 gFull = (x * GRADUATED_FEE_BPS) / BPS_DENOMINATOR;
        PoolId id = key.toId();
        (uint160 p,, uint24 protocolFee, uint24 lpFee) = StateLibrary.getSlot0(poolManager, id);
        uint128 liq = StateLibrary.getLiquidity(poolManager, id);
        uint256 cap = LaunchMath.ammCapacity(
            p, liq, protocolFee, lpFee, params.zeroForOne, params.sqrtPriceLimitX96, key.tickSpacing, x
        );
        if (x - gFull <= cap) return (gFull, x - gFull);
        uint256 d = BPS_DENOMINATOR - GRADUATED_FEE_BPS;
        g = cap == 0 ? 0 : (cap * GRADUATED_FEE_BPS + d - 1) / d;
        return (g, cap);
    }

    /// @notice LaunchHook._graduate steps (b) through (f), same order: seed POL under the insideFlip
    ///         whitelist, renounce mint, finalize the phase, emit Graduated.
    function graduate(
        IPoolManager poolManager,
        PoolId poolId,
        PoolKey calldata key,
        Launch storage L,
        uint256 quoteForPOL
    ) external {
        uint256 remainingInventory = uint256(L.curveSupply) > L.tokensSold ? uint256(L.curveSupply) - L.tokensSold : 0;

        // (b) seed POL into the same PoolId at the final curve marginal price.
        TransientSlot.tstore(TransientSlot.asBoolean(INSIDE_FLIP_SLOT), true);
        _seedPOL(poolManager, poolId, key, L, quoteForPOL, remainingInventory);
        TransientSlot.tstore(TransientSlot.asBoolean(INSIDE_FLIP_SLOT), false);

        // (c) renounce mint permanently (AFTER POL is seeded, spec 1.5c / L1).
        LaunchToken(L.token).renounceMint();

        // (e) finalize.
        L.phase = ILaunchHook.Phase.Graduated;

        // (f) emit for the graduated badge / subgraph (spec 1.9).
        emit LaunchHookEvents.Graduated(poolId, quoteForPOL, remainingInventory);
    }

    /// @notice LaunchHook._settleTokenSide, verbatim: claims first, mint only the shortfall.
    /// @dev External so the hook's bonding path shares this one copy.
    function settleTokenSide(IPoolManager poolManager, Currency tokenCur, address token, uint256 amount) external {
        _settleTokenSide(poolManager, tokenCur, token, amount);
    }

    function _seedPOL(
        IPoolManager poolManager,
        PoolId poolId,
        PoolKey calldata key,
        Launch storage L,
        uint256 quoteForPOL,
        uint256 tokensForPOL
    ) private {
        uint160 terminalSqrtPriceX96 = LaunchMath.curveTerminalSqrtPriceX96(
            L.basePrice, L.slope, L.targetCursor, Currency.unwrap(key.currency0) == L.token
        );
        int24 tickLower = TickMath.minUsableTick(key.tickSpacing);
        int24 tickUpper = TickMath.maxUsableTick(key.tickSpacing);
        bool tokenIsCurrency0 = (Currency.unwrap(key.currency0) == L.token);
        (uint256 amount0, uint256 amount1) =
            tokenIsCurrency0 ? (tokensForPOL, quoteForPOL) : (quoteForPOL, tokensForPOL);
        int256 liquidityDelta = int256(
            uint256(POLMath.polLiquidity(terminalSqrtPriceX96, tickLower, tickUpper, amount0, amount1))
        );
        // RESIDUAL FAIL-SAFE (see the hook's _seedPOL note): skip an empty add rather than strand
        // the launch at the target forever.
        if (liquidityDelta == 0) {
            emit LaunchHookEvents.Graduated(poolId, 0, 0);
            return;
        }
        ModifyLiquidityParams memory mp = ModifyLiquidityParams({
            tickLower: tickLower,
            tickUpper: tickUpper,
            liquidityDelta: liquidityDelta,
            salt: bytes32(uint256(uint160(address(this)))) // hook-owned position (delegatecall: the hook)
        });
        (BalanceDelta callerDelta,) = poolManager.modifyLiquidity(key, mp, "");
        _settlePOLDeltas(poolManager, key, L, callerDelta);
    }

    function _settlePOLDeltas(IPoolManager poolManager, PoolKey calldata key, Launch storage L, BalanceDelta callerDelta)
        private
    {
        bool tokenIsCurrency0 = (Currency.unwrap(key.currency0) == L.token);
        int128 d0 = callerDelta.amount0();
        int128 d1 = callerDelta.amount1();

        // currency0 side
        if (d0 < 0) {
            uint256 owed0 = uint256(uint128(-d0));
            if (tokenIsCurrency0) _settleTokenSide(poolManager, key.currency0, L.token, owed0);
            else key.currency0.settle(poolManager, address(this), owed0, true);
        } else if (d0 > 0) {
            key.currency0.take(poolManager, address(this), uint256(uint128(d0)), true);
        }

        // currency1 side
        if (d1 < 0) {
            uint256 owed1 = uint256(uint128(-d1));
            if (tokenIsCurrency0) key.currency1.settle(poolManager, address(this), owed1, true);
            else _settleTokenSide(poolManager, key.currency1, L.token, owed1);
        } else if (d1 > 0) {
            key.currency1.take(poolManager, address(this), uint256(uint128(d1)), true);
        }
    }

    function _settleTokenSide(IPoolManager poolManager, Currency tokenCur, address token, uint256 amount) private {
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
}
