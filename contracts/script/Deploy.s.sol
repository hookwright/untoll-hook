// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {Hooks} from "v4-core/libraries/Hooks.sol";
import {HookMiner} from "v4-periphery/utils/HookMiner.sol";

import {LaunchHook} from "../src/LaunchHook.sol";
import {LaunchToken} from "../src/token/LaunchToken.sol";
import {TokenFactory} from "../src/token/TokenFactory.sol";
import {ILaunchHook} from "../src/interfaces/ILaunchHook.sol";

/// @title Deploy
/// @notice Deploys the UNTOLL implementation set. Testnet target: Robinhood Chain, chain id 46630.
///
/// @dev NO PRIVATE KEY IS READ HERE, BY DESIGN. This script does not call `vm.envUint("PRIVATE_KEY")`
///      and must never be changed to. The deployer lives in a Foundry keystore, so broadcast with:
///
///        forge script script/Deploy.s.sol:Deploy \
///          --rpc-url $RH_TESTNET_RPC --account deployer --broadcast
///
///      `--account deployer` makes `vm.startBroadcast()` (no argument) use the keystore account and
///      prompts for its password. No raw key ever touches disk, `.env`, or this repo.
///
///      Public, non-secret config (safe to commit; these are addresses and a URL, not credentials):
///        RH_TESTNET_RPC = https://rpc.testnet.chain.robinhood.com   (chain id 46630)
///        POOL_MANAGER   = 0x8366a39cc670b4001a1121b8f6a443a643e40951
///                         MEASURED 2026-07-16: a real v4 PoolManager is ALREADY LIVE at this
///                         address on 46630 TESTNET, not just mainnet (v4 deploys
///                         deterministically, so it lands on the same address everywhere).
///                         24,010 bytes of code; owner() and the v4-specific extsload(0) both
///                         return 0x9701fb0aDe1E269c8f64Ec0C7b3cfADB31A13A52, which is v4's Owned
///                         layout. DO NOT deploy our own. See CHAIN_46630_FINDINGS.md section 4.
///        TREASURY       = bucket-1 recipient, WELDED into the implementation (immutable)
///        PAUSE_GUARDIAN = the pause multisig, also welded (immutable)
///
/// @dev WHY THE IMPLEMENTATION MUST BE ADDRESS-MINED (verified against the checkout, 2026-07-16):
///      `BaseHook`'s constructor calls `_validateHookAddress(this)` ->
///      `Hooks.validateHookPermissions(this, getHookPermissions())`, which reverts
///      `HookAddressNotValid` unless the deployed address's low bits EXACTLY match the permission
///      bitmap. That check runs on the IMPLEMENTATION's own address at construction, so a plain
///      `new LaunchHook(...)` REVERTS. The previous draft did exactly that and was flagged
///      "do not ship as-is"; it would have failed on first broadcast.
///
///      Under Decision 1 (one EIP-1167 clone per launch) you therefore mine TWICE:
///        1. HERE, once, for the implementation (its constructor validates itself), and
///        2. per launch, for each clone, via `bytes32 hookSalt` on TokenFactory.launch()
///           (AMENDED_HANDOFF section 5.6, with the salt's high 20 bytes bound to msg.sender).
///      Clones never run the constructor, so they are not validated at creation; `PoolManager`
///      validates them at `initialize` instead (PoolManager.sol:126), which is correct and
///      sufficient. v4 only ever inspects ADDRESS BITS, never code, so a clone is a valid hook:
///      `isValidHookAddress` / `validateHookPermissions` / `hasPermission` are all `internal pure`
///      and structurally cannot read code.
contract Deploy is Script {
    /// @notice The permission bits LaunchHook.getHookPermissions() requests. MUST stay in sync with
    ///         the hook; HookMiner searches for an address carrying exactly these.
    uint160 internal constant PERMS = uint160(
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG
            | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
            | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
    );

    /// @notice The canonical Arachnid deterministic-deployment-proxy.
    /// @dev VERIFIED PRESENT on Robinhood Chain testnet (operator, 2026-07-16): `eth_getCode`
    ///      against https://rpc.testnet.chain.robinhood.com returns the canonical proxy bytecode,
    ///      and `eth_chainId` returns 0xb626 = 46630. The mined address will match; no self-deployed
    ///      CREATE2 factory is needed. The earlier "unverified" flag from BUILD_REPORT is CLEARED.
    ///      (Chain id note: an aggregator snippet claiming 46646 is WRONG. Do not trust it.)
    address internal constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;

    function run() external {
        address poolManager = vm.envAddress("POOL_MANAGER");
        address treasury = vm.envAddress("TREASURY");
        address pauseGuardian = vm.envAddress("PAUSE_GUARDIAN");
        uint256 creationFee = vm.envOr("CREATION_FEE", uint256(0));

        // THE DEPLOY OWNER, PASSED EXPLICITLY (fixed 2026-07-19). See LaunchHook's constructor for
        // the full account. Short version: the hook is CREATE2-deployed through the canonical
        // Arachnid proxy below, so inside its constructor `msg.sender` is that proxy, not the
        // operator. The hook used to infer `deployOwner` from `msg.sender`, which made `setFactory`
        // and `setHookToken` permanently uncallable on any real deploy. Defaults to this script's
        // sender (`--sender`, or the `--account` keystore address), overridable via DEPLOY_OWNER.
        address deployOwner = vm.envOr("DEPLOY_OWNER", msg.sender);
        require(deployOwner != address(0), "Deploy: deployOwner unset");
        console2.log("deploy owner (may wire the factory):", deployOwner);

        // Mine the implementation address OFF-broadcast (pure computation, no transaction).
        bytes memory hookArgs = abi.encode(IPoolManager(poolManager), treasury, pauseGuardian, deployOwner);
        (address minedHook, bytes32 hookSalt) =
            HookMiner.find(CREATE2_DEPLOYER, PERMS, type(LaunchHook).creationCode, hookArgs);
        console2.log("mined implementation address:", minedHook);

        vm.startBroadcast();

        // 1. token implementation (EIP-1167 clone target for LaunchToken).
        LaunchToken tokenImpl = new LaunchToken();

        // 2. the hook IMPLEMENTATION, CREATE2-deployed to the mined permission-encoded address.
        //    Its constructor self-validates, so this only succeeds at a correctly-mined address.
        LaunchHook hookImpl =
            new LaunchHook{salt: hookSalt}(IPoolManager(poolManager), treasury, pauseGuardian, deployOwner);
        require(address(hookImpl) == minedHook, "Deploy: hook address mismatch");

        // 3. factory, wired to the hook implementation + the token clone target.
        TokenFactory factory = new TokenFactory(
            IPoolManager(poolManager), ILaunchHook(address(hookImpl)), address(tokenImpl), creationFee, treasury
        );

        // 4. Wire the factory once (one-way, deployOwner-gated).
        //    NOTE (Decision 1): this wires the IMPLEMENTATION. Each per-launch CLONE is wired
        //    separately by TokenFactory calling `LaunchHook(clone).initialize()` in the same
        //    transaction that creates it, because clones do not run constructors and start with
        //    `factory == address(0)`.
        hookImpl.setFactory(address(factory));

        vm.stopBroadcast();

        console2.log("LaunchHook impl:", address(hookImpl));
        console2.log("LaunchToken impl:", address(tokenImpl));
        console2.log("TokenFactory:", address(factory));
        // The registry is deployed by the factory's constructor (step 3), so it lands in the same
        // broadcast and its sole writer is bound to the factory at the instant it exists. Nothing to
        // wire afterwards; it is already correct or the factory deploy reverted.
        console2.log("ReputationRegistry:", address(factory.registry()));
    }
}
