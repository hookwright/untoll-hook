// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

// Gate round 3 (seat 2 F5): stateful invariants over the LIVE money paths that the older suites
// do not reach: the locked split (_accrueLockedSplit, not the FeeRouterHarness._accrueSplit path),
// the graduated fee on all four paths including exact-output, both sweeps, the timelocked vault,
// the guardian cap lever, and the escrow ledger across three pools and two quote decimals.

import {CommonBase} from "forge-std/Base.sol";
import {StdCheats} from "forge-std/StdCheats.sol";
import {StdUtils} from "forge-std/StdUtils.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {PoolSwapTest} from "v4-core/test/PoolSwapTest.sol";
import {SwapParams} from "v4-core/types/PoolOperation.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {CustomRevert} from "v4-core/libraries/CustomRevert.sol";
import {LaunchToken} from "../../src/token/LaunchToken.sol";
import {ILaunchHook} from "../../src/interfaces/ILaunchHook.sol";
import {LaunchHookErrors} from "../../src/interfaces/Errors.sol";
import {LaunchHookHarness} from "../mocks/LaunchHookHarness.sol";
import {LaunchPoolBase} from "./LaunchPoolBase.sol";

contract MoneyHandler is CommonBase, StdCheats, StdUtils {
    LaunchHookHarness public immutable hook;
    PoolSwapTest public immutable router;
    address public immutable owner;
    address public immutable guardian;

    PoolKey[3] internal keys;
    PoolId[3] public ids;
    address[3] public toks;
    MockERC20[3] public quotes;
    uint8[3] public dec;
    address[3] public crewKeys;

    address[3] internal actors = [address(0xA11CE), address(0xB0B), address(0xCA401)];
    address[3] internal vaults = [address(0xFA11), address(0xFA22), address(0xFA33)];

    // ghosts
    uint256[3] public ghost_crewPaid;
    uint256[3] public ghost_buybackPaid;
    uint256 public ghost_crewByNonKey; // must stay 0
    uint256 public ghost_buybackMisdirected; // must stay 0
    uint256 public ghost_vaultEarly; // must stay 0
    uint256 public ghost_gradFeeOff; // must stay 0
    uint256 public ghost_capBlockedExisting; // must stay 0
    uint256 public ghost_unexpectedRevert; // must stay 0
    uint256 public ghost_gradSwaps;
    uint256[4] public ghost_gradPath; // exact-in buy, exact-out buy, exact-in sell, exact-out sell
    uint256 public ghost_crewSweeps;
    uint256 public ghost_buybackSweeps;
    uint256 public ghost_capSets;

    bytes4 internal constant PRICE_LIMIT_ALREADY_EXCEEDED = 0x7c9c6e8f; // PriceLimitAlreadyExceeded(uint160,uint160)
    bytes4 internal constant ERC20_INSUFFICIENT_BALANCE = 0xe450d38c; // ERC20InsufficientBalance(address,uint256,uint256)

    event FeeOff(uint256 pool, uint256 path, int256 amt, uint256 fee, uint256 gross);
    event OffAllowlist(uint256 pool, bool isBuy, int256 amt, bytes reason);

    constructor(
        LaunchHookHarness h,
        PoolSwapTest r,
        address owner_,
        address guardian_,
        PoolKey[3] memory k,
        address[3] memory t,
        MockERC20[3] memory q,
        address[3] memory ck
    ) {
        hook = h;
        router = r;
        owner = owner_;
        guardian = guardian_;
        for (uint256 i = 0; i < 3; ++i) {
            keys[i] = k[i];
            ids[i] = PoolIdLibrary.toId(k[i]);
            toks[i] = t[i];
            quotes[i] = q[i];
            dec[i] = q[i].decimals();
            crewKeys[i] = ck[i];
            for (uint256 a = 0; a < 3; ++a) {
                q[i].mint(actors[a], 1e40);
                vm.startPrank(actors[a]);
                q[i].approve(address(r), type(uint256).max);
                LaunchToken(t[i]).approve(address(r), type(uint256).max);
                vm.stopPrank();
            }
        }
    }

    function _unit(uint256 i) internal view returns (uint256) {
        return 10 ** dec[i];
    }

    function _buyDir(uint256 i) internal view returns (bool) {
        return Currency.unwrap(keys[i].currency0) == address(quotes[i]);
    }

    function _graduated(uint256 i) internal view returns (bool) {
        return hook.phaseOf(ids[i]) == ILaunchHook.Phase.Graduated;
    }

    function _booked(uint256 i) internal view returns (uint256 b) {
        (b,) = hook.exposed_accrualTotals(ids[i]);
    }

    // ---------------------------------------------------------------- swaps
    function buy(uint256 p, uint256 a, uint256 amt) external {
        uint256 i = bound(p, 0, 2);
        _swap(i, actors[bound(a, 0, 2)], true, -int256(bound(amt, _unit(i) / 100, 6 * _unit(i))), 0);
    }

    function graduate(uint256 p, uint256 a) external {
        uint256 i = bound(p, 0, 2);
        (, uint256 target) = hook.progressOf(ids[i]);
        _swap(i, actors[bound(a, 0, 2)], true, -int256(target * 12 / 10), 0);
    }

    function sell(uint256 p, uint256 a, uint256 frac) external {
        uint256 i = bound(p, 0, 2);
        address actor = actors[bound(a, 0, 2)];
        uint256 bal = LaunchToken(toks[i]).balanceOf(actor);
        if (bal < 1e7) return;
        _swap(i, actor, false, -int256(bound(frac, 1e6, bal - 1e6)), 2);
    }

    /// @dev Exact-output, graduated pools only (bonding exact-output is a separate, measured surface).
    function gradExactOut(uint256 p, uint256 a, uint256 amt, bool isBuy) external {
        uint256 i = bound(p, 0, 2);
        if (!_graduated(i)) i = 0; // pool 0 is graduated in setUp
        address actor = actors[bound(a, 0, 2)];
        if (isBuy) {
            _swap(i, actor, true, int256(bound(amt, 1, 5_000 ether)), 1);
        } else {
            if (LaunchToken(toks[i]).balanceOf(actor) == 0) return _swap(i, actor, true, -int256(_unit(i)), 0);
            _swap(i, actor, false, int256(bound(amt, 1, _unit(i) / 2)), 3);
        }
    }

    function gradExactInSell(uint256 p, uint256 a, uint256 frac) external {
        uint256 i = bound(p, 0, 2);
        if (!_graduated(i)) i = 0;
        address actor = actors[bound(a, 0, 2)];
        uint256 bal = LaunchToken(toks[i]).balanceOf(actor);
        if (bal < 2) return _swap(i, actor, true, -int256(_unit(i)), 0);
        _swap(i, actor, false, -int256(bound(frac, 1, bal / 2)), 2);
    }

    function _swap(uint256 i, address actor, bool isBuy, int256 amt, uint256 path) internal {
        bool zfo = isBuy == _buyDir(i);
        bool wasGrad = _graduated(i);
        uint256 q0 = quotes[i].balanceOf(actor);
        uint256 f0 = _booked(i);
        uint160 limit = zfo ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;
        vm.prank(actor);
        try router.swap(
            keys[i],
            SwapParams({zeroForOne: zfo, amountSpecified: amt, sqrtPriceLimitX96: limit}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        ) {
            if (!wasGrad) return;
            uint256 fee = _booked(i) - f0;
            uint256 q1 = quotes[i].balanceOf(actor);
            uint256 gross = isBuy ? q0 - q1 : (q1 - q0) + fee;
            // exactly 1.00% of the gross quote, within one wei of fee, on every graduated path
            uint256 pth = amt < 0 ? (isBuy ? 0 : 2) : (isBuy ? 1 : 3);
            bool off = fee * 100 + 99 < gross || fee * 100 > gross + 99;
            // exact-output never rounds under 1.00%
            if (amt > 0 && fee * 100 < gross) off = true;
            if (off) {
                ghost_gradFeeOff++;
                emit FeeOff(i, pth, amt, fee, gross);
            }
            ghost_gradSwaps++;
            ghost_gradPath[pth]++;
        } catch (bytes memory reason) {
            bytes4 sel = _inner(reason);
            if (sel == LaunchHookErrors.TvlCapExceeded.selector) ghost_capBlockedExisting++;
            // GraduatedPartialFill: an expected refusal. The round 4 rule: a graduated swap whose
            // fee is taken up front (exact-input buy, exact-output sell) must fill in full, or the
            // fee would exceed 1.00% of the quote that moved.
            // PriceLimitAlreadyExceeded (v4-core Pool): an expected refusal. Exact-output buys may
            // walk a small graduated pool (pool 2, 1,000-token supply) to MAX_SQRT_PRICE - 1, and
            // a later buy with that same limit is refused by the core, not the hook.
            // ERC20InsufficientBalance on path 3 only: an exact-output sell names the quote OUT,
            // so the handler cannot pre-size the token IN; the router's transferFrom refuses an
            // actor who holds too few tokens. Scoped to path 3 so an underfunded settle anywhere
            // else still counts.
            else if (
                sel != LaunchHookErrors.InvalidCurveParams.selector
                    && sel != LaunchHookErrors.GraduatedPartialFill.selector
                    && sel != PRICE_LIMIT_ALREADY_EXCEEDED
                    && !(path == 3 && sel == ERC20_INSUFFICIENT_BALANCE)
            ) {
                ghost_unexpectedRevert++;
                emit OffAllowlist(i, isBuy, amt, reason);
            }
        }
    }

    // ---------------------------------------------------------------- sweeps, vault, caps, time
    function sweepCrew(uint256 p, uint256 c) external {
        uint256 i = bound(p, 0, 2);
        uint256 who = bound(c, 0, 3);
        address caller = who == 3 ? crewKeys[i] : actors[who];
        address dest = address(uint160(0xD000 + i));
        uint256 owed = hook.claimableCrew(ids[i]);
        uint256 d0 = quotes[i].balanceOf(dest);
        vm.prank(caller);
        try hook.sweepCrew(ids[i], dest) {
            if (caller != crewKeys[i]) ghost_crewByNonKey++;
            uint256 got = quotes[i].balanceOf(dest) - d0;
            if (got != owed) ghost_crewByNonKey++;
            ghost_crewPaid[i] += got;
            ghost_crewSweeps++;
        } catch {}
    }

    function sweepBuyback(uint256 p, uint256 c) external {
        uint256 i = bound(p, 0, 2);
        address caller = actors[bound(c, 0, 2)];
        address v = hook.buybackVault();
        address pend = hook.pendingBuybackVault();
        uint256 owed = hook.claimableBuyback(ids[i]);
        uint256 v0 = quotes[i].balanceOf(v);
        uint256 p0 = pend == address(0) ? 0 : quotes[i].balanceOf(pend);
        uint256 c0 = quotes[i].balanceOf(caller);
        vm.prank(caller);
        try hook.sweepBuyback(ids[i]) {
            if (quotes[i].balanceOf(v) - v0 != owed) ghost_buybackMisdirected++;
            if (pend != address(0) && pend != v && quotes[i].balanceOf(pend) != p0) ghost_buybackMisdirected++;
            if (quotes[i].balanceOf(caller) != c0 && caller != v) ghost_buybackMisdirected++;
            ghost_buybackPaid[i] += owed;
            ghost_buybackSweeps++;
        } catch {}
    }

    function queueVault(uint256 s) external {
        vm.prank(owner);
        hook.setBuybackVault(vaults[bound(s, 0, 2)]);
    }

    function executeVault() external {
        uint256 eta = hook.pendingBuybackVaultEta();
        try hook.executeBuybackVaultChange() {
            if (block.timestamp < eta) ghost_vaultEarly++;
        } catch {}
    }

    function setCaps(uint256 pc, uint256 gc) external {
        uint256 mp = hook.MAX_POOL_CAP();
        uint256 mg = hook.MAX_GLOBAL_CAP();
        vm.prank(guardian);
        hook.setTvlCaps(bound(pc, 0, mp), bound(gc, 0, mg));
        ghost_capSets++;
    }

    function warp(uint256 s) external {
        vm.warp(block.timestamp + bound(s, 1 hours, 3 days));
    }

    function _inner(bytes memory reason) internal pure returns (bytes4 sel) {
        if (reason.length < 4) return bytes4(0);
        assembly {
            sel := mload(add(reason, 0x20))
        }
        if (sel == CustomRevert.WrappedError.selector) {
            bytes memory payload = new bytes(reason.length - 4);
            for (uint256 k = 0; k < payload.length; ++k) {
                payload[k] = reason[k + 4];
            }
            (,, bytes memory inner,) = abi.decode(payload, (address, bytes4, bytes, bytes));
            if (inner.length >= 4) {
                assembly {
                    sel := mload(add(inner, 0x20))
                }
            }
        }
    }
}

contract MoneyPathsInvariant is LaunchPoolBase {
    MoneyHandler internal mh;
    MockERC20 internal usdc;
    PoolKey[3] internal mk;

    function setUp() public override {
        super.setUp();
        excludeContract(address(handler)); // the base suite's handler drives its own suites

        usdc = new MockERC20("USD", "USD", 6);
        ILaunchHook.LaunchParams memory p;
        p.creator = creator;
        p.graduationTarget = uint96(TARGET);
        p.curveSupply = uint128(CURVE_SUPPLY);
        p.tradeFeeBps = 200;
        p.perWalletCapBps = 10_000;
        p.bucketBps = [uint16(1500), 4500, 2500, 1500];
        (address tB,) = factory.launch(Currency.wrap(address(quote)), "B", "B", p);
        p.graduationTarget = uint96(10_000 * 1e6);
        p.curveSupply = uint128(1_000 ether); // the supply a 6-decimal curve can solve (F7)
        (address tC,) = factory.launch(Currency.wrap(address(usdc)), "C", "C", p);

        mk[0] = key;
        mk[1] = _keyFor(address(quote), tB);
        mk[2] = _keyFor(address(usdc), tC);
        address[3] memory ck = [address(0xC1), address(0xC2), address(0xC3)];
        for (uint256 i = 0; i < 3; ++i) {
            hook.setCrewKey(PoolIdLibrary.toId(mk[i]), ck[i]);
        }
        hook.setBuybackVault(address(0xFA00));

        mh = new MoneyHandler(
            hook, swapRouter, address(this), pauseGuardian, mk, [launchToken, tB, tC], [quote, quote, usdc], ck
        );
        mh.graduate(0, 0); // pool 0 starts graduated so the graduated paths are live from call one
        require(hook.phaseOf(PoolIdLibrary.toId(mk[0])) == ILaunchHook.Phase.Graduated, "setup: no flip");
        targetContract(address(mh));
        // Round 4: target the actions only. The public ghost and config getters were fuzz targets
        // too, which diluted a 64-call run enough that one in a few hundred ran no graduated swap
        // and tripped the vacuity guard in afterInvariant.
        bytes4[] memory sel = new bytes4[](11);
        sel[0] = MoneyHandler.buy.selector;
        sel[1] = MoneyHandler.graduate.selector;
        sel[2] = MoneyHandler.sell.selector;
        sel[3] = MoneyHandler.gradExactOut.selector;
        sel[4] = MoneyHandler.gradExactInSell.selector;
        sel[5] = MoneyHandler.sweepCrew.selector;
        sel[6] = MoneyHandler.sweepBuyback.selector;
        sel[7] = MoneyHandler.queueVault.selector;
        sel[8] = MoneyHandler.executeVault.selector;
        sel[9] = MoneyHandler.setCaps.selector;
        sel[10] = MoneyHandler.warp.selector;
        targetSelector(FuzzSelector({addr: address(mh), selectors: sel}));
    }

    function invariant_lockedSplitExact() public view {
        uint256 acc = hook.exposed_accPrecision();
        for (uint256 i = 0; i < 3; ++i) {
            (uint256 pr, uint256 cr, uint256 cw, uint256 bb, uint256 rw,,) = hook.exposed_bucketsScaled(mh.ids(i));
            uint256 total = pr + cr + cw + bb + rw;
            assertEq(rw, 0, "a fee reached the dead reward bucket");
            assertEq(total % acc, 0, "buckets do not sum to a whole-wei fee");
            assertEq(cr, total * 4500 / 10_000, "creator share not exactly 45%");
            assertEq(cw, total * 2500 / 10_000, "crew share not exactly 25%");
            assertEq(bb, total * 1500 / 10_000, "buyback share not exactly 15%");
            assertEq(pr, total * 1500 / 10_000, "protocol share not exactly 15%");
        }
    }

    function invariant_graduatedFeeOnePercentEveryPath() public view {
        assertEq(mh.ghost_gradFeeOff(), 0, "a graduated swap paid other than 1.00% of gross quote");
    }

    function invariant_crewSweepOnlyKeyOnceWithinEscrow() public view {
        assertEq(mh.ghost_crewByNonKey(), 0, "crew swept by a non-key or paid other than claimable");
        uint256 acc = hook.exposed_accPrecision();
        for (uint256 i = 0; i < 3; ++i) {
            (,, uint256 cw,,, uint256 cs,) = hook.exposed_bucketsScaled(mh.ids(i));
            assertEq(mh.ghost_crewPaid(i) * acc, cs, "crew paid != crew swept ledger");
            assertLe(cs, cw, "crew swept more than accrued");
        }
    }

    function invariant_buybackSweepOnlyToVault() public view {
        assertEq(mh.ghost_buybackMisdirected(), 0, "buyback value left to other than the standing vault");
        assertEq(mh.ghost_vaultEarly(), 0, "vault change applied inside the 48h delay");
        uint256 acc = hook.exposed_accPrecision();
        for (uint256 i = 0; i < 3; ++i) {
            (,,, uint256 bb,,, uint256 bs) = hook.exposed_bucketsScaled(mh.ids(i));
            assertEq(mh.ghost_buybackPaid(i) * acc, bs, "buyback paid != swept ledger");
            assertLe(bs, bb, "buyback swept more than accrued");
        }
    }

    function invariant_escrowLedger() public view {
        uint256 e18;
        uint256 e6;
        uint256 total;
        for (uint256 i = 0; i < 3; ++i) {
            PoolId id = mh.ids(i);
            if (hook.phaseOf(id) != ILaunchHook.Phase.Bonding) continue;
            (uint256 raised,) = hook.progressOf(id);
            if (i == 2) {
                e6 += raised;
                total += raised * 1e12;
            } else {
                e18 += raised;
                total += raised;
            }
        }
        assertEq(hook.escrowedByQuote(address(quote)), e18, "18-dec escrow ledger desynced");
        assertEq(hook.escrowedByQuote(address(usdc)), e6, "6-dec escrow ledger desynced");
        assertEq(hook.escrowedTotal(), total, "normalised escrow total desynced");
    }

    function invariant_capsNeverBlockExistingPools() public view {
        assertEq(mh.ghost_capBlockedExisting(), 0, "the guardian cap lever blocked a buy on an existing pool");
        assertEq(mh.ghost_unexpectedRevert(), 0, "a swap reverted with a selector off the allowlist");
    }

    function afterInvariant() public view {
        assertGt(mh.ghost_gradSwaps(), 0, "no graduated swap ran: the fee invariant is vacuous");
    }
}
