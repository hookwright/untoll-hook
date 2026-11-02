// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {PoolManager} from "v4-core/PoolManager.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {Hooks} from "v4-core/libraries/Hooks.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {LPFeeLibrary} from "v4-core/libraries/LPFeeLibrary.sol";
import {HookMiner} from "v4-periphery/utils/HookMiner.sol";

import {LaunchHookHarness} from "../mocks/LaunchHookHarness.sol";
import {LaunchToken} from "../../src/token/LaunchToken.sol";
import {TokenFactory} from "../../src/token/TokenFactory.sol";
import {ILaunchHook} from "../../src/interfaces/ILaunchHook.sol";

/// @title HookTestBase
/// @notice Shared v4 + LaunchHook setup for the unit/integration/invariant suites.
/// @dev Uses the v4-core Deployers mixin to get a live PoolManager and helper routers, and
///      HookMiner to find a salt whose CREATE2 address carries the exact permission bitmap
///      getHookPermissions() returns. This is the standard v4 hook test setup; we do not hand-roll it.
abstract contract HookTestBase is Test, Deployers {
    using PoolIdLibrary for PoolKey;

    LaunchHookHarness internal hook;
    TokenFactory internal factory;
    address internal tokenImpl;

    PoolId internal poolId;
    address internal launchToken;

    address internal treasury = address(0x7EA);
    address internal pauseGuardian = address(0x9A4D); // disjoint from treasury (M4)
    address internal creator = address(0xC0FFEE);
    address internal alice = address(0xA11CE);
    address internal bob = address(0xB0B);

    uint64 internal launchBlock;

    // The permission bits LaunchHook.getHookPermissions() requests (mirror for the miner).
    uint160 internal constant PERMS = uint160(
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG
            | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
            | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
    );

    function setUp() public virtual {
        // 1. Deploy the v4 PoolManager + periphery routers (Deployers helper), and two sorted mock
        //    currencies so the pool has real, ordered currency0/currency1 to initialize against
        //    (without this, currency0 == currency1 == address(0) and initialize reverts
        //    CurrenciesOutOfOrderOrEqual). The guard/lifecycle tests key off an initialized pool.
        deployFreshManagerAndRouters();
        deployMintAndApprove2Currencies();

        // 2. Deploy the launch-token implementation (EIP-1167 clone target).
        tokenImpl = address(new LaunchToken());

        // 3. Mine a hook address that encodes the permission bits, then CREATE2-deploy the harness.
        bytes memory args = abi.encode(IPoolManager(address(manager)), treasury, pauseGuardian, address(this));
        (address hookAddr, bytes32 salt) =
            HookMiner.find(address(this), PERMS, type(LaunchHookHarness).creationCode, args);
        hook = new LaunchHookHarness{salt: salt}(IPoolManager(address(manager)), treasury, pauseGuardian, address(this));
        require(address(hook) == hookAddr, "HookTestBase: hook address mismatch");

        // 4. Deploy the factory and wire it as the sole registrar.
        factory = new TokenFactory(IPoolManager(address(manager)), ILaunchHook(address(hook)), tokenImpl, 0, treasury);
        hook.setFactory(address(factory));

        // 5. Register one launch directly via the factory-only path (the harness lets the test act
        //    as the factory so we can register without driving the full launch() glue when a test
        //    only needs the registered state). We use a canonical currency pair and fuzzable params.
        launchBlock = uint64(block.number);
        _registerDefaultLaunch();
    }

    /// @dev Register a default launch so the unit/anti-sniper/pause tests have live state to read.
    ///      Currencies come from Deployers (currency0/currency1). The token side is a fresh clone so
    ///      the hook is its sole minter.
    function _registerDefaultLaunch() internal {
        ILaunchHook.LaunchParams memory p;
        p.creator = creator;
        p.graduationTarget = 10 ether;
        p.curveSupply = 1_000_000 ether;
        p.snipeWindow = 20;
        p.tradeFeeBps = 200; // 2.00%, locked
        p.snipeStartBps = 500; // 5.00% at block 0
        p.perWalletCapBps = 100; // 1% of target per sender in the window
        p.creatorAllocationBps = 0;
        p.bucketBps = [uint16(1500), 4500, 2500, 1500]; // the locked split

        // Build a canonical dynamic-fee key with the deployed hook attached.
        key = PoolKey({
            currency0: currency0,
            currency1: currency1,
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });
        poolId = key.toId();

        // Initialize the v4 pool so it exists on the PoolManager. Without this, any call routed
        // through the manager (a swap, or an external modifyLiquidity) reverts PoolNotInitialized
        // BEFORE our hook's guards run, which masked the real guard errors in the FlipReentrancy
        // guard-shape tests. The hook's _beforeInitialize only checks the pause gate, so this is a
        // plain init. SQRT_PRICE_1_1 is a valid placeholder opening price for the bonding phase
        // (external LPing is locked during bonding regardless of the price).
        manager.initialize(key, SQRT_PRICE_1_1);

        // The harness exposes a test-only registrar that clones a token and calls registerLaunch
        // as the factory, so tests get registered state without the full pool-init plumbing.
        launchToken = hook.harness_registerLaunch(key, tokenImpl, p);
    }

    /// @dev Default Model A split used across the suites.
    function _splitA() internal pure returns (uint16[4] memory) {
        return [uint16(4500), 3000, 2500, 0];
    }
}
