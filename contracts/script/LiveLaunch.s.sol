// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;
// LIVE LAUNCH on the 46630 testnet: house token zero, one buy, one sell. Fail closed: block.chainid must be 46630 AND
// LIVE_LAUNCH=true must be in the env; any other chain id (mainnet included) reverts before a single call is made.
// PHASE=launch : deploys a quote token (mint 1000) and a swap router, launches house token zero through FACTORY.
// PHASE=buy    : one buy of AMOUNT quote wei (use 1000000000000000000 = 1.0 quote). Needs QUOTE ROUTER TOKEN.
// PHASE=sell   : sells half of the sender's token balance. Needs QUOTE ROUTER TOKEN.
// The snipe window is one block: run buy in a later block than launch (forge --slow waits for each receipt).
// Env: POOL_MANAGER HOOK FACTORY REGISTRY PHASE LIVE_LAUNCH (REGISTRY must have code; the launch path does not take it directly).
import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {Vm} from "forge-std/Vm.sol";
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

contract LiveLaunch is Script {
    using PoolIdLibrary for PoolKey;
    uint256 internal constant LIVE_CHAIN_ID = 46630;
    bytes32 internal constant FEE_SPLIT_SIG = keccak256("FeeSplit(bytes32,uint256,uint256,uint256,uint256,uint256)");

    function _liveGuard() internal view {
        require(block.chainid == LIVE_CHAIN_ID, "LiveLaunch: wrong chain id");
        require(_liveFlag(), "LiveLaunch: LIVE_LAUNCH=true not set");
    }

    function _liveFlag() internal view virtual returns (bool) {
        return vm.envOr("LIVE_LAUNCH", false);
    }

    function run() external {
        _liveGuard();
        IPoolManager pm = IPoolManager(vm.envAddress("POOL_MANAGER"));
        LaunchHook hook = LaunchHook(vm.envAddress("HOOK"));
        TokenFactory factory = TokenFactory(vm.envAddress("FACTORY"));
        require(address(hook).code.length > 0 && address(factory).code.length > 0, "LiveLaunch: HOOK or FACTORY has no code");
        require(hook.factory() == address(factory), "LiveLaunch: hook.factory != FACTORY");
        require(vm.envAddress("REGISTRY").code.length > 0, "LiveLaunch: REGISTRY has no code");
        bytes32 ph = keccak256(bytes(vm.envString("PHASE")));
        vm.startBroadcast();
        if (ph == keccak256("launch")) {
            _launch(pm, factory);
        } else if (ph == keccak256("buy") || ph == keccak256("sell")) {
            _swap(hook, ph == keccak256("buy"), pm);
        } else {
            revert("LiveLaunch: PHASE must be launch, buy or sell");
        }
        vm.stopBroadcast();
    }

    function _launch(IPoolManager pm, TokenFactory factory) internal {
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
    }

    function _swap(LaunchHook hook, bool buy, IPoolManager) internal {
        address quote = vm.envAddress("QUOTE");
        address token = vm.envAddress("TOKEN");
        PoolSwapTest router = PoolSwapTest(vm.envAddress("ROUTER"));
        uint256 amt = buy ? vm.envUint("AMOUNT") : LaunchToken(token).balanceOf(msg.sender) / 2;
        require(amt > 0, "LiveLaunch: zero amount");
        (address c0, address c1) = quote < token ? (quote, token) : (token, quote);
        PoolKey memory key = PoolKey(Currency.wrap(c0), Currency.wrap(c1), LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, IHooks(address(hook)));
        bool zeroForOne = buy ? (quote == c0) : (token == c0);
        uint160 lim = zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;
        vm.recordLogs();
        router.swap(key, SwapParams({zeroForOne: zeroForOne, amountSpecified: -int256(amt), sqrtPriceLimitX96: lim}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}), "");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        console2.log(buy ? "BUY amount in" : "SELL amount in", amt);
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(hook) && logs[i].topics[0] == FEE_SPLIT_SIG) {
                (uint256 fee, uint256 t, uint256 c, uint256 r, uint256 s) = abi.decode(logs[i].data, (uint256, uint256, uint256, uint256, uint256));
                console2.log("FeeSplit fee/treasury/creator/rewards/sink");
                console2.log(fee, t, c);
                console2.log(r, s);
            }
        }
        console2.log("PHASE uint", uint256(hook.phaseOf(key.toId())));
    }
}
