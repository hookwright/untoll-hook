// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// Verifier B, gate branch 08ff925. Probes of the round 6/6b/6c library refactor.
import {Vm} from "forge-std/Vm.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {PoolSwapTest} from "v4-core/test/PoolSwapTest.sol";
import {SwapParams} from "v4-core/types/PoolOperation.sol";
import {LaunchPoolBase} from "../invariant/LaunchPoolBase.sol";
import {LaunchToken} from "../../src/token/LaunchToken.sol";
import {ILaunchHook} from "../../src/interfaces/ILaunchHook.sol";
import {GraduationLib} from "../../src/curve/GraduationLib.sol";

contract VerifyBTest is LaunchPoolBase {
    using PoolIdLibrary for PoolKey;

    address internal bob = address(0xB0B);
    bytes32 internal constant SWAP_SIG = keccak256("Swap(bytes32,address,int128,int128,uint160,uint128,int24,uint24)");

    function setUp() public override {
        super.setUp();
        _fund(alice);
        _fund(bob);
    }

    function _fund(address a) internal {
        quote.mint(a, 1e30);
        vm.startPrank(a);
        quote.approve(address(swapRouter), type(uint256).max);
        LaunchToken(launchToken).approve(address(swapRouter), type(uint256).max);
        vm.stopPrank();
    }

    function _swap(address actor, bool zfo, int256 amt) internal {
        uint160 limit = zfo ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;
        vm.prank(actor);
        swapRouter.swap(
            key,
            SwapParams({zeroForOne: zfo, amountSpecified: amt, sqrtPriceLimitX96: limit}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    function _buyDir() internal view returns (bool) {
        return Currency.unwrap(key.currency1) == launchToken;
    }

    function _quoteIs0() internal view returns (bool) {
        return Currency.unwrap(key.currency0) == address(quote);
    }

    function _booked() internal view returns (uint256 b) {
        (b,) = hook.exposed_accrualTotals(poolId);
    }

    function _graduate() internal {
        _swap(bob, _buyDir(), -int256(12 ether));
        assertEq(uint256(hook.phaseOf(poolId)), uint256(ILaunchHook.Phase.Graduated), "setup: no flip");
    }

    function _ammQuoteLeg(Vm.Log[] memory logs) internal view returns (uint256) {
        for (uint256 i = logs.length; i > 0; i--) {
            Vm.Log memory l = logs[i - 1];
            if (l.emitter == address(manager) && l.topics[0] == SWAP_SIG) {
                (int128 a0, int128 a1,,,,) = abi.decode(l.data, (int128, int128, uint160, uint128, int24, uint24));
                int128 q = _quoteIs0() ? a0 : a1;
                return q < 0 ? uint256(uint128(-q)) : uint256(uint128(q));
            }
        }
        revert("no Swap event");
    }

    // (a) library constant == keccak of the literal, and the hook source declares the SAME literal.
    function test_B_a_transientSlotsEqualHookKeys() public view {
        string memory src = vm.readFile("src/LaunchHook.sol");
        string[5] memory names = ["insideFlip", "splitLock", "gradFee", "gradSwap", "crossSpec"];
        string[5] memory vars = ["_INSIDE_FLIP_SLOT", "_SPLIT_LOCK_SLOT", "_GRAD_FEE_SLOT", "_GRAD_SWAP_SLOT", "_CROSS_SPEC_SLOT"];
        bytes32[5] memory lib = [
            GraduationLib.INSIDE_FLIP_SLOT,
            GraduationLib.SPLIT_LOCK_SLOT,
            GraduationLib.GRAD_FEE_SLOT,
            GraduationLib.GRAD_SWAP_SLOT,
            GraduationLib.CROSS_SPEC_SLOT
        ];
        string memory q = string(abi.encodePacked(bytes1(0x22)));
        for (uint256 i; i < 5; i++) {
            string memory lit = string.concat("untoll.launchhook.transient.", names[i]);
            assertEq(lib[i], keccak256(bytes(lit)), names[i]);
            // Round 7 (LOW-2): the hook no longer carries its own literal; it aliases the library.
            string memory decl = string.concat(vars[i], " = GraduationLib.", _strip(vars[i]));
            assertTrue(vm.contains(src, decl), decl);
            assertFalse(vm.contains(src, string.concat(q, lit, q)), lit);
        }
    }

    function _strip(string memory v) internal pure returns (string memory) {
        bytes memory b = bytes(v);
        bytes memory o = new bytes(b.length - 1);
        for (uint256 j = 1; j < b.length; j++) o[j - 1] = b[j];
        return string(o);
    }

    // (a) behavioural: the library SETS splitLock, the hook CLEARS it. Were the keys different the
    // second graduated swap in this one transaction would revert ReentrantSteadyState.
    function test_B_a_splitLockSetByLibClearedByHookSameTx() public {
        _graduate();
        bool b = _buyDir();
        _swap(alice, b, -int256(0.5 ether));
        _swap(alice, b == false, -int256(1 ether));
        _swap(alice, b, int256(1 ether));
        _swap(alice, b == false, int256(0.1 ether));
    }

    // (e) exact-output graduated BUY: fee == ceil(leg * 100 / 9900) on the AMM quote leg.
    function testFuzz_B_e_exactOutputBuyFeeIsGrossUpOfAmmLeg(uint256 out) public {
        _graduate();
        out = bound(out, 1, 50 ether);
        uint256 q0 = quote.balanceOf(alice);
        uint256 b0 = _booked();
        vm.recordLogs();
        _swap(alice, _buyDir(), int256(out));
        uint256 leg = _ammQuoteLeg(vm.getRecordedLogs());
        uint256 paid = q0 - quote.balanceOf(alice);
        uint256 f = (leg * 100 + 9900 - 1) / 9900;
        assertEq(paid, leg + f, "paid vs leg + grossUp(leg)");
        assertEq(_booked() - b0, f, "booked vs fee taken");
    }

    // (e) the ceiling boundary: leg*100 % 9900 == 0 must NOT round up; every other leg must.
    function test_B_e_exactOutputBoundaryRounding() public {
        _graduate();
        bool hitExact;
        bool hitRound;
        for (uint256 out = 1e15; out < 1e15 + 2000; out++) {
            if (hitExact && hitRound) break;
            uint256 q0 = quote.balanceOf(alice);
            vm.recordLogs();
            _swap(alice, _buyDir(), int256(out));
            uint256 leg = _ammQuoteLeg(vm.getRecordedLogs());
            uint256 paid = q0 - quote.balanceOf(alice);
            assertEq(paid, leg + (leg * 100 + 9899) / 9900, "boundary");
            if ((leg * 100) % 9900 == 0) hitExact = true;
            else hitRound = true;
        }
        assertTrue(hitExact, "exact boundary not reached");
        assertTrue(hitRound, "rounding case not reached");
    }

    // (e) exact-input graduated SELL: fee == floor(1.00%) of the gross AMM quote out.
    function testFuzz_B_e_exactInputSellFeeIsFloorOfAmmLeg(uint256 amt) public {
        _graduate();
        _swap(alice, _buyDir(), -int256(5 ether));
        amt = bound(amt, 1e6, LaunchToken(launchToken).balanceOf(alice));
        uint256 q0 = quote.balanceOf(alice);
        uint256 b0 = _booked();
        vm.recordLogs();
        _swap(alice, _buyDir() == false, -int256(amt));
        uint256 leg = _ammQuoteLeg(vm.getRecordedLogs());
        uint256 got = quote.balanceOf(alice) - q0;
        uint256 f = (leg * 100) / 10_000;
        assertEq(got, leg - f, "got vs leg - floor fee");
        assertEq(_booked() - b0, f, "booked vs fee taken");
    }

    // (g) info item 1: a queued vault change never expires.
    function test_B_g_queuedVaultChangeExecutesAYearLater() public {
        hook.setBuybackVault(address(0xFA11));
        hook.setBuybackVault(address(0xFA22));
        vm.warp(block.timestamp + 365 days);
        vm.prank(address(0xDEAD));
        hook.executeBuybackVaultChange();
        assertEq(hook.buybackVault(), address(0xFA22));
    }

    // (g) info item 2: the owner may set the first crew key to itself and sweep.
    function test_B_g_ownerSelfSetsFirstCrewKeyAndSweeps() public {
        _swap(alice, _buyDir(), -int256(2 ether));
        uint256 c = hook.claimableCrew(poolId);
        assertGt(c, 0, "no crew accrual");
        hook.setCrewKey(poolId, address(this));
        uint256 before = quote.balanceOf(address(0xBEEF));
        hook.sweepCrew(poolId, address(0xBEEF));
        assertEq(quote.balanceOf(address(0xBEEF)) - before, c);
    }
}
