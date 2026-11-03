// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {PoolKey} from "v4-core/types/PoolKey.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {StateLibrary} from "v4-core/libraries/StateLibrary.sol";
import {LaunchToken} from "../../src/token/LaunchToken.sol";
import {ILaunchHook} from "../../src/interfaces/ILaunchHook.sol";
import {LaunchHookErrors} from "../../src/interfaces/Errors.sol";
import {Seat3GateTest} from "./Seat3Gate.t.sol";

/// Verifier A, independent equivalence checks across the round 6b/6c library moves.
contract VerifyATest is Seat3GateTest {
    // (6.1) graduated exact-output buy pays exactly 1.00% (GraduationLib.graduatedAfterSwap path)
    function test_VA_gradExactOutBuyOnePercent() public {
        _graduate();
        uint256[4] memory outs = [uint256(1 ether), 37 ether, 100 ether, 2_500 ether];
        for (uint256 i; i < 4; i++) {
            uint256 b0 = _booked(poolId);
            uint256 q0 = quote.balanceOf(alice);
            uint256 t0 = LaunchToken(launchToken).balanceOf(alice);
            _swap(key, alice, _buyDir(key, launchToken), int256(outs[i]));
            uint256 f = _booked(poolId) - b0;
            uint256 paid = q0 - quote.balanceOf(alice);
            emit log_named_uint("VA1 out", outs[i]);
            emit log_named_uint("VA1 paid", paid);
            emit log_named_uint("VA1 fee", f);
            assertEq(LaunchToken(launchToken).balanceOf(alice) - t0, outs[i], "exact-out not delivered");
            assertEq(f, (paid - f + 98) / 99, "fee != ceil(ammIn/99)");
            assertGe(f * 100, paid, "under 1.00%");
            assertLt(f * 100, paid + 99, "over 1.00%");
        }
    }

    // (6.2) crossing buys: values logged for byte comparison against round-5 commit 2144051
    function test_VA_crossingBuyFeeValues() public {
        bool zfo = _buyDir(key, launchToken);
        uint256 b0 = _booked(poolId);
        uint256 q0 = quote.balanceOf(bob);
        uint256 t0 = LaunchToken(launchToken).balanceOf(bob);
        _swap(key, bob, zfo, -int256(12 ether)); // no limit: overflow fills on the AMM
        emit log_named_uint("VA2a paid", q0 - quote.balanceOf(bob));
        emit log_named_uint("VA2a fee", _booked(poolId) - b0);
        emit log_named_uint("VA2a tokensOut", LaunchToken(launchToken).balanceOf(bob) - t0);
    }

    function test_VA_crossingBuyLimitedFeeValues() public {
        bool zfo = _buyDir(key, launchToken);
        _swap(key, alice, zfo, -int256(4 ether));
        (uint160 p0,,,) = StateLibrary.getSlot0(manager, poolId);
        uint160 limit = zfo ? p0 - 1 : p0 + 1;
        uint256 b0 = _booked(poolId);
        uint256 q0 = quote.balanceOf(bob);
        _swapL(key, bob, zfo, -int256(12 ether), limit); // overflow left unfilled (S3-1)
        emit log_named_uint("VA2b paid", q0 - quote.balanceOf(bob));
        emit log_named_uint("VA2b fee", _booked(poolId) - b0);
    }

    function test_VA_crossingBuyBigFeeValues() public {
        bool zfo = _buyDir(key, launchToken);
        uint256 b0 = _booked(poolId);
        uint256 q0 = quote.balanceOf(bob);
        _swap(key, bob, zfo, -int256(25 ether));
        emit log_named_uint("VA2c paid", q0 - quote.balanceOf(bob));
        emit log_named_uint("VA2c fee", _booked(poolId) - b0);
    }

    // (6.3) the hook itself (not only the factory) refuses a non-locked split, after the LaunchInitLib move
    function test_VA_registerLaunchRefusesNonLockedSplit() public {
        ILaunchHook.LaunchParams memory p = _p(uint96(TARGET), uint128(CURVE_SUPPLY));
        p.bucketBps = [uint16(1500), 4500, 2000, 2000]; // sums to 10_000, not the locked split
        PoolKey memory k = _keyFor(address(quote), address(0xBEEF));
        vm.prank(address(factory));
        vm.expectRevert(LaunchHookErrors.InvalidBucketSplit.selector);
        hook.registerLaunch(k, address(0xBEEF), p);
    }

    function test_VA_registerLaunchAcceptsLockedSplit_control() public {
        ILaunchHook.LaunchParams memory p = _p(uint96(TARGET), uint128(CURVE_SUPPLY));
        (address tok, ) = factory.launch(Currency.wrap(address(quote)), "VA", "VA", p);
        assertTrue(tok != address(0), "locked split launch failed");
    }

}
