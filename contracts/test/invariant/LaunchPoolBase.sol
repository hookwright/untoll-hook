// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {Hooks} from "v4-core/libraries/Hooks.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {LPFeeLibrary} from "v4-core/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "v4-core/libraries/StateLibrary.sol";
import {HookMiner} from "v4-periphery/utils/HookMiner.sol";

import {LaunchHookHarness} from "../mocks/LaunchHookHarness.sol";
import {LaunchToken} from "../../src/token/LaunchToken.sol";
import {TokenFactory} from "../../src/token/TokenFactory.sol";
import {ILaunchHook} from "../../src/interfaces/ILaunchHook.sol";
import {LaunchHandler} from "./handlers/LaunchHandler.sol";

abstract contract LaunchPoolBase is Test, Deployers {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    LaunchHookHarness internal hook;
    TokenFactory internal factory;
    MockERC20 internal quote;
    address internal tokenImpl;

    address internal launchToken;
    PoolId internal poolId;
    LaunchHandler internal handler;

    address internal treasury = address(0x7EA);
    address internal pauseGuardian = address(0x9A4D);
    address internal creator = address(0xC0FFEE);
    address internal alice = address(0xA11CE);

    uint256 internal constant TARGET = 10 ether;
    uint256 internal constant CURVE_SUPPLY = 1_000_000 ether;
    uint16 internal constant TRADE_FEE_BPS = 200; // 2.00%, the locked curve rate (ruling 2026-10-31)

    uint160 internal constant PERMS = uint160(
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG
            | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
            | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
    );

    function setUp() public virtual {
        deployFreshManagerAndRouters();

        quote = new MockERC20("Quote", "Q", 18);
        tokenImpl = address(new LaunchToken());

        bytes memory args = abi.encode(IPoolManager(address(manager)), treasury, pauseGuardian, address(this));
        (address hookAddr, bytes32 salt) =
            HookMiner.find(address(this), PERMS, type(LaunchHookHarness).creationCode, args);
        hook = new LaunchHookHarness{salt: salt}(IPoolManager(address(manager)), treasury, pauseGuardian, address(this));
        require(address(hook) == hookAddr, "LaunchPoolBase: hook address mismatch");

        factory = new TokenFactory(IPoolManager(address(manager)), ILaunchHook(address(hook)), tokenImpl, 0, treasury);
        hook.setFactory(address(factory));

        ILaunchHook.LaunchParams memory p;
        p.creator = creator;
        p.graduationTarget = uint96(TARGET);
        p.curveSupply = uint128(CURVE_SUPPLY);
        p.snipeWindow = 0; // see the header note: the cap meters the router, not the actor
        p.tradeFeeBps = TRADE_FEE_BPS;
        p.snipeStartBps = 0; // ignored by the hook (derived from k)
        p.perWalletCapBps = 10_000;
        p.creatorAllocationBps = 0;
        p.bucketBps = [uint16(1500), 4500, 2500, 1500]; // the locked split

        (launchToken, poolId) = factory.launch(Currency.wrap(address(quote)), "Meme", "MEME", p);

        // `key` is the Deployers state variable the LP-guard helpers in FlipReentrancy drive.
        key = _keyFor(address(quote), launchToken);
        require(PoolId.unwrap(key.toId()) == PoolId.unwrap(poolId), "LaunchPoolBase: key/id mismatch");

        handler = new LaunchHandler(hook, IPoolManager(address(manager)), swapRouter, key, quote, launchToken);
        targetContract(address(handler));
    }

    function _keyFor(address a, address b) internal view returns (PoolKey memory k) {
        (Currency c0, Currency c1) = a < b ? (Currency.wrap(a), Currency.wrap(b)) : (Currency.wrap(b), Currency.wrap(a));
        k = PoolKey({
            currency0: c0,
            currency1: c1,
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });
    }

    // ------------------------------------------------------------------------------------------
    // Shared end-of-run assertions. Both LaunchHandler-driven suites mix these in so neither can
    // silently regress to "passes while never leaving Bonding".
    // ------------------------------------------------------------------------------------------

    /// @dev THE ANTI-VACUITY GATE. Foundry calls afterInvariant() at the end of the run. If the
    ///      fuzzer never crossed the graduation threshold then every phase-boundary assertion in
    ///      this suite held vacuously and the suite is back to proving nothing, so that is a
    ///      FAILURE, not a pass. This is the assertion whose absence let the old suites look green.
    function _assertReachedGraduation() internal {
        assertGt(handler.ghost_graduations(), 0, "the fuzzer never crossed graduation: suite is vacuous");
        assertEq(
            uint256(hook.exposed_phase(poolId)),
            uint256(ILaunchHook.Phase.Graduated),
            "graduation counted but the pool is not Graduated"
        );
    }

    /// @dev Every revert the handler caught must be on the documented allowlist. A blanket catch is
    ///      what hid the dead pool for two passes; this makes a NEW revert type fail the run instead
    ///      of vanishing. See LaunchHandler for the allowlist and the justification per selector.
    function _assertOnlyAllowlistedReverts() internal {
        uint256 n = handler.revertSelectorCount();
        for (uint256 i = 0; i < n; ++i) {
            bytes4 sel = handler.revertSelectorAt(i);
            assertTrue(
                handler.isAllowlistedRevert(sel), "handler caught a revert that is NOT on the documented allowlist"
            );
        }
    }
}
