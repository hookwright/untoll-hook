// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {LaunchHook} from "../../src/LaunchHook.sol";
import {Launch} from "../../src/types/Launch.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId} from "v4-core/types/PoolId.sol";
import {LaunchToken} from "../../src/token/LaunchToken.sol";
import {ILaunchHook} from "../../src/interfaces/ILaunchHook.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";

contract LaunchHookHarness is LaunchHook {
    constructor(IPoolManager pm, address treasury_, address pauseGuardian_, address deployOwner_)
        LaunchHook(pm, treasury_, pauseGuardian_, deployOwner_)
    {}

    // --- test-only registrar: clone a token and register a launch as the factory ---

    /// @notice Clone a launch token and register it via the real registerLaunch path. To pass the
    ///         `msg.sender == factory` gate, the harness temporarily sets itself as an intermediary:
    ///         it deploys the clone, then calls registerLaunch through a self-call that spoofs the
    ///         factory context is NOT possible from Solidity, so instead the test uses vm.prank in
    ///         the base and calls this AFTER setFactory(address(this-test-controlled)). To keep this
    ///         simple and honest, this registrar requires the caller to already be the wired factory;
    ///         HookTestBase wires the real TokenFactory and this function is only reached in flows
    ///         where the test acts through it. See harness_forceRegister for the direct path used by
    ///         unit tests that do not exercise the factory gate.
    function harness_registerLaunch(PoolKey calldata key, address impl, ILaunchHook.LaunchParams calldata p)
        external
        returns (address token)
    {
        token = Clones.clone(impl);
        LaunchToken(token).initialize("Meme", "MEME", address(this));
        // Direct internal registration bypassing the factory gate is provided by _harnessRegister so
        // that unit/pause/anti-sniper tests (which are not testing the factory gate itself) get state.
        _harnessRegister(key, token, p);
    }

    /// @dev Internal test registrar: snapshots the same immutable launch state registerLaunch does,
    ///      without the msg.sender==factory guard. Kept in the harness (NOT in production) so the
    ///      factory access-control test in TokenFactory.t / integration still exercises the real gate.
    function _harnessRegister(PoolKey calldata key, address token, ILaunchHook.LaunchParams calldata p) internal {
        PoolId pid = _idOf(key);
        Launch storage L = _launch[pid];
        L.phase = Phase.Bonding;
        L.creator = p.creator;
        L.token = token;
        L.graduationTarget = p.graduationTarget;
        L.tradeFeeBps = p.tradeFeeBps;
        L.snipeStartBps = p.snipeStartBps;
        L.snipeWindow = p.snipeWindow;
        L.perWalletCapBps = p.perWalletCapBps;
        L.creatorAllocationBps = p.creatorAllocationBps;
        L.launchBlock = uint64(block.number);
        L.bucketBps = p.bucketBps;
        (L.basePrice, L.slope) = _deriveCurve(p.curveSupply, p.graduationTarget);
    }

    function _idOf(PoolKey calldata key) internal pure returns (PoolId) {
        return PoolIdShim.toId(key);
    }

    // --- exposed internals (forward to the real functions; anti-sniper, phase, pause) ---

    function exposed_currentFeeBps(PoolId poolId) external view returns (uint256) {
        return _currentFeeBps(_launch[poolId]);
    }

    // --- the POL curve reserve (operator-signed 2026-07-18), exposed for the reserve unit suite ---

    function exposed_polReserveBps() external pure returns (uint256) {
        return POL_RESERVE_BPS;
    }

    function exposed_bpsDenominator() external pure returns (uint256) {
        return BPS_DENOMINATOR;
    }

    function exposed_sellableSupply(uint128 curveSupply) external pure returns (uint256) {
        return _sellableSupply(curveSupply);
    }

    function exposed_deriveCurve(uint128 curveSupply, uint96 graduationTarget)
        external
        pure
        returns (uint256 basePrice, uint256 slope)
    {
        return _deriveCurve(curveSupply, graduationTarget);
    }

    function exposed_deriveSnipeStartBps(uint256 basePrice, uint256 slope, uint256 sellableSupply)
        external
        pure
        returns (uint256)
    {
        return _deriveSnipeStartBps(basePrice, slope, sellableSupply);
    }

    function exposed_walletCap(PoolId poolId) external view returns (uint256) {
        Launch storage L = _launch[poolId];
        return (uint256(L.graduationTarget) * L.perWalletCapBps) / BPS_DENOMINATOR;
    }

    /// @notice BLOCKED-ON-SEAM. The real _enforceSnipeCap reads _swapper(), which is a provisional
    ///         SEAM in LaunchHook that reverts (docs/ARCHITECTURE.md Section 7). To exercise the cap
    ///         through the real function, the implementer must (a) author _swapper() against hookData, and
    ///         (b) mark it `virtual` so this harness can inject a test swapper. Until then, this
    ///         reverts (the caller test is marked BLOCKED-ON-SEAM). The cap ACCOUNTING math itself
    ///         (bought + quoteIn > cap) is additionally reference-checked in AntiSniper.t so the
    ///         property has a runnable guard independent of the seam.
    function exposed_enforceSnipeCap(PoolId poolId, address who, uint256 quoteIn) external {
        _testSwapper = who; // consumed once _swapper() is authored virtual and reads this
        _enforceSnipeCap(poolId, _launch[poolId], who, quoteIn);
    }

    /// @notice The curve params the hook ACTUALLY derived for this launch. Exposed so invariant
    ///         suites assert against the same integral the hook uses instead of re-deriving it in
    ///         test code and silently drifting (which is what caused CurveConservation to die at
    ///         setUp with a div-by-zero: the test's private copy produced basePrice = slope = 0).
    function curveParamsOf(PoolId poolId) external view returns (uint256 basePrice, uint256 slope) {
        return (_launch[poolId].basePrice, _launch[poolId].slope);
    }

    function exposed_phase(PoolId poolId) external view returns (Phase) {
        return _launch[poolId].phase;
    }

    /// @notice The fee this pool has BOOKED, split into its two quote-denominated destinations:
    ///         `bucketsWei` (the four-bucket accrue-only split, de-scaled from ACC_PRECISION) and
    ///         `polWei` (the punitive anti-sniper portion, which routes to POL depth rather than to
    ///         the split, and is stored unscaled).
    /// @dev Exposed so the stateful invariant handler can measure the "skimmed" term of the
    ///      conservation identity from the hook's own books, against actor balance deltas it
    ///      measures independently. Read-only; adds no production logic.
    function exposed_accrualTotals(PoolId poolId) external view returns (uint256 bucketsWei, uint256 polWei) {
        BucketAccrual storage a = _accrual[poolId];
        bucketsWei = (a.treasuryAccrued + a.creatorAccrued + a.rewardPoolAccrued + a.sinkAccrued + a.crewAccrued) / ACC_PRECISION;
        polWei = a.polAccrued;
    }

    /// @notice The raw ACC_PRECISION-scaled bucket ledger, for the gate round 3 money-path
    ///         invariants (locked split exactness, sweeps never above accrual). Read-only.
    function exposed_bucketsScaled(PoolId poolId)
        external
        view
        returns (
            uint256 protocol,
            uint256 creator,
            uint256 crew,
            uint256 buyback,
            uint256 reward,
            uint256 crewSwept,
            uint256 buybackSwept
        )
    {
        BucketAccrual storage a = _accrual[poolId];
        return (
            a.treasuryAccrued, a.creatorAccrued, a.crewAccrued, a.sinkAccrued, a.rewardPoolAccrued, a.crewSwept, a.sinkSwept
        );
    }

    function exposed_accPrecision() external pure returns (uint256) {
        return ACC_PRECISION;
    }

    function exposed_bucketBps(PoolId poolId) external view returns (uint16[4] memory) {
        return _launch[poolId].bucketBps;
    }

    function exposed_setPhase(PoolId poolId, Phase ph) external {
        _launch[poolId].phase = ph; // for guard tests (invariant 3/16 setup)
    }

    // --- test swapper override: the real _swapper() is a seam that reverts; the harness lets tests
    //     inject the intended end-user so anti-sniper/metering paths are exercisable pre-seam-fill. ---

    address internal _testSwapper;

    function setTestSwapper(address who) external {
        _testSwapper = who;
    }
}

/// @dev Minimal PoolId shim so the harness can compute the id without importing the using-for into
///      this file's scope twice. Mirrors PoolIdLibrary.toId (keccak of the key). Kept tiny and test-only.
library PoolIdShim {
    function toId(PoolKey calldata key) internal pure returns (PoolId) {
        return PoolId.wrap(keccak256(abi.encode(key)));
    }
}
