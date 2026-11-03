// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;
// FORK ONLY, enforced by _forkGuard(): block.chainid must be 46630 AND FORK_ONLY=true must be in the env. Never broadcast to a live chain. Rehearses launch, buy, sell, graduation (pm/orchestrate/2026-11-04/untoll/FORK_DEPLOY.md).
// Needs the ArbSys stub on anvil: cast rpc anvil_setCode 0x0000000000000000000000000000000000000064 0x435f5260205ff3
import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {LPFeeLibrary} from "v4-core/libraries/LPFeeLibrary.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {SwapParams} from "v4-core/types/PoolOperation.sol";
import {PoolSwapTest} from "v4-core/test/PoolSwapTest.sol";
import {LaunchHook} from "../src/LaunchHook.sol";
import {LaunchToken} from "../src/token/LaunchToken.sol";
import {TokenFactory} from "../src/token/TokenFactory.sol";
import {ILaunchHook} from "../src/interfaces/ILaunchHook.sol";

contract ForkRehearsal is Script {
    using PoolIdLibrary for PoolKey;
    uint256 internal constant FORK_CHAIN_ID = 46630;

    /// @dev Fail closed: refuses to run unless the chain id is the 46630 fork AND the operator set
    ///      FORK_ONLY=true in the env. A missing or false FORK_ONLY reverts, so this script cannot
    ///      reach a live RPC by accident (verifier B, 2026-11-03).
    function _forkGuard() internal view {
        require(block.chainid == FORK_CHAIN_ID, "ForkRehearsal: wrong chain id");
        require(_forkOnlyFlag(), "ForkRehearsal: FORK_ONLY=true not set");
    }

    /// @dev Virtual so the guard test can set the flag per test: vm.setEnv writes the shared
    ///      process environment and forge runs tests in parallel, so env-based tests race.
    function _forkOnlyFlag() internal view virtual returns (bool) {
        return vm.envOr("FORK_ONLY", false);
    }

    function run() external {
        _forkGuard();
        IPoolManager pm = IPoolManager(vm.envAddress("POOL_MANAGER"));
        LaunchHook hook = LaunchHook(vm.envAddress("HOOK"));
        TokenFactory factory = TokenFactory(vm.envAddress("FACTORY"));
        string memory phase = vm.envString("PHASE");
        vm.startBroadcast();
        if (keccak256(bytes(phase)) == keccak256("launch")) {
            MockERC20 quote = new MockERC20("Quote", "Q", 18);
            PoolSwapTest router = new PoolSwapTest(pm);
            quote.mint(msg.sender, 1_000 ether);
            quote.approve(address(router), type(uint256).max);
            ILaunchHook.LaunchParams memory p;
            p.creator = msg.sender;
            p.graduationTarget = 10 ether;
            p.curveSupply = 1_000_000 ether;
            p.snipeWindow = 1;
            p.tradeFeeBps = 200;
            p.snipeStartBps = 500;
            p.perWalletCapBps = 100;
            p.bucketBps = [uint16(1500), 4500, 2500, 1500];
            (address token, PoolId id) = factory.launch(Currency.wrap(address(quote)), "House Zero", "ZERO", p);
            LaunchToken(token).approve(address(router), type(uint256).max);
            console2.log("QUOTE", address(quote));
            console2.log("ROUTER", address(router));
            console2.log("TOKEN", token);
            console2.logBytes32(PoolId.unwrap(id));
        } else {
            address quote = vm.envAddress("QUOTE");
            address token = vm.envAddress("TOKEN");
            PoolSwapTest router = PoolSwapTest(vm.envAddress("ROUTER"));
            uint256 amt = vm.envUint("AMOUNT");
            bool buy = keccak256(bytes(phase)) == keccak256("buy");
            (address c0, address c1) = quote < token ? (quote, token) : (token, quote);
            PoolKey memory key = PoolKey(Currency.wrap(c0), Currency.wrap(c1), LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, IHooks(address(hook)));
            bool zeroForOne = buy ? (quote == c0) : (token == c0);
            uint160 lim = zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;
            router.swap(key, SwapParams({zeroForOne: zeroForOne, amountSpecified: -int256(amt), sqrtPriceLimitX96: lim}),
                PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}), "");
            console2.log("PHASE uint", uint256(hook.phaseOf(key.toId())));
        }
        vm.stopBroadcast();
    }
}
