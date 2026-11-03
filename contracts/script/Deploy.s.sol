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

        // LINKED LIBRARIES, PINNED (round 7, LOW-1). LaunchHook's bytecode links five external
        // libraries, and two of those link three more. Their addresses are baked into the hook's
        // creation code, so they decide the mined hook address. Left to the tool, they land wherever
        // the running forge version puts them (forge 1.7.1 happens to CREATE2 them at an implicit
        // salt; older versions used the sender's nonce). Here every library is CREATE2-deployed
        // through the canonical proxy at a FIXED salt, its address computed before anything is
        // sent, and linked into the hook's creation code by hand. Same compiler output, same
        // salts: same library addresses and the same hook address on any chain, from any nonce.
        Libs memory libs = _libAddresses();
        bytes memory hookCode = _hookCreationCode(libs);

        // Mine the implementation address OFF-broadcast (pure computation, no transaction).
        bytes memory hookArgs = abi.encode(IPoolManager(poolManager), treasury, pauseGuardian, deployOwner);
        (address minedHook, bytes32 hookSalt) = HookMiner.find(CREATE2_DEPLOYER, PERMS, hookCode, hookArgs);
        console2.log("mined implementation address:", minedHook);

        vm.startBroadcast();

        // 0. the linked libraries, dependency order, each skipped if already present.
        _deployLibs(libs);

        // 1. token implementation (EIP-1167 clone target for LaunchToken).
        LaunchToken tokenImpl = new LaunchToken();

        // 2. the hook IMPLEMENTATION, CREATE2-deployed to the mined permission-encoded address.
        //    Its constructor self-validates, so this only succeeds at a correctly-mined address.
        LaunchHook hookImpl = LaunchHook(_create2(hookSalt, bytes.concat(hookCode, hookArgs)));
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

    // ------------------------------------------------------------------ linked libraries (LOW-1)

    struct Libs {
        address bondingCurve;
        address polMath;
        address feeLib;
        address launchAdmin;
        address launchMath;
        address launchInitLib;
        address graduationLib;
    }

    struct Link {
        string fqn;
        address at;
    }

    /// @notice Fixed CREATE2 salt per library. Changing one moves that library and the hook.
    function _salt(string memory name) internal pure returns (bytes32) {
        return keccak256(bytes(string.concat("untoll.v1.lib.", name)));
    }

    function _bc() internal view returns (bytes memory) {
        return _code("BondingCurve", new Link[](0));
    }

    function _pm() internal view returns (bytes memory) {
        return _code("POLMath", new Link[](0));
    }

    function _fl() internal view returns (bytes memory) {
        return _code("FeeLib", new Link[](0));
    }

    function _la() internal view returns (bytes memory) {
        return _code("LaunchAdmin", new Link[](0));
    }

    function _lm(Libs memory l) internal view returns (bytes memory) {
        Link[] memory k = new Link[](1);
        k[0] = Link("src/curve/BondingCurve.sol:BondingCurve", l.bondingCurve);
        return _code("LaunchMath", k);
    }

    function _li(Libs memory l) internal view returns (bytes memory) {
        Link[] memory k = new Link[](2);
        k[0] = Link("src/curve/BondingCurve.sol:BondingCurve", l.bondingCurve);
        k[1] = Link("src/curve/LaunchMath.sol:LaunchMath", l.launchMath);
        return _code("LaunchInitLib", k);
    }

    function _gl(Libs memory l) internal view returns (bytes memory) {
        Link[] memory k = new Link[](2);
        k[0] = Link("src/curve/LaunchMath.sol:LaunchMath", l.launchMath);
        k[1] = Link("src/curve/POLMath.sol:POLMath", l.polMath);
        return _code("GraduationLib", k);
    }

    function _hookCreationCode(Libs memory l) internal view returns (bytes memory) {
        Link[] memory k = new Link[](5);
        k[0] = Link("src/admin/LaunchAdmin.sol:LaunchAdmin", l.launchAdmin);
        k[1] = Link("src/curve/BondingCurve.sol:BondingCurve", l.bondingCurve);
        k[2] = Link("src/curve/GraduationLib.sol:GraduationLib", l.graduationLib);
        k[3] = Link("src/curve/LaunchInitLib.sol:LaunchInitLib", l.launchInitLib);
        k[4] = Link("src/fees/FeeLib.sol:FeeLib", l.feeLib);
        return _code("LaunchHook", k);
    }

    /// @notice Every library address, computed from its linked creation code and fixed salt.
    function _libAddresses() internal view returns (Libs memory l) {
        l.bondingCurve = _addr("BondingCurve", _bc());
        l.polMath = _addr("POLMath", _pm());
        l.feeLib = _addr("FeeLib", _fl());
        l.launchAdmin = _addr("LaunchAdmin", _la());
        l.launchMath = _addr("LaunchMath", _lm(l));
        l.launchInitLib = _addr("LaunchInitLib", _li(l));
        l.graduationLib = _addr("GraduationLib", _gl(l));
        console2.log("lib BondingCurve:", l.bondingCurve);
        console2.log("lib POLMath:", l.polMath);
        console2.log("lib FeeLib:", l.feeLib);
        console2.log("lib LaunchAdmin:", l.launchAdmin);
        console2.log("lib LaunchMath:", l.launchMath);
        console2.log("lib LaunchInitLib:", l.launchInitLib);
        console2.log("lib GraduationLib:", l.graduationLib);
    }

    function _deployLibs(Libs memory l) internal {
        require(_create2(_salt("BondingCurve"), _bc()) == l.bondingCurve, "Deploy: BondingCurve");
        require(_create2(_salt("POLMath"), _pm()) == l.polMath, "Deploy: POLMath");
        require(_create2(_salt("FeeLib"), _fl()) == l.feeLib, "Deploy: FeeLib");
        require(_create2(_salt("LaunchAdmin"), _la()) == l.launchAdmin, "Deploy: LaunchAdmin");
        require(_create2(_salt("LaunchMath"), _lm(l)) == l.launchMath, "Deploy: LaunchMath");
        require(_create2(_salt("LaunchInitLib"), _li(l)) == l.launchInitLib, "Deploy: LaunchInitLib");
        require(_create2(_salt("GraduationLib"), _gl(l)) == l.graduationLib, "Deploy: GraduationLib");
    }

    function _addr(string memory name, bytes memory code) internal pure returns (address) {
        return vm.computeCreate2Address(_salt(name), keccak256(code), CREATE2_DEPLOYER);
    }

    /// @notice Creation code from the compiled artifact with every link placeholder replaced.
    ///         Refuses code that still carries an unresolved library placeholder.
    function _code(string memory name, Link[] memory links) internal view returns (bytes memory) {
        string memory json = vm.readFile(string.concat("out/", name, ".sol/", name, ".json"));
        string memory obj = vm.parseJsonString(json, ".bytecode.object");
        for (uint256 i; i < links.length; i++) {
            string memory ph =
                string.concat("__$", _slice(vm.toString(keccak256(bytes(links[i].fqn))), 2, 36), "$__");
            require(vm.contains(obj, ph), string.concat("Deploy: no placeholder for ", links[i].fqn));
            obj = vm.replace(obj, ph, _slice(vm.toString(links[i].at), 2, 42));
        }
        require(!vm.contains(obj, "__$"), string.concat("Deploy: unlinked library left in ", name));
        return vm.parseBytes(obj);
    }

    function _slice(string memory s, uint256 from, uint256 to) internal pure returns (string memory) {
        bytes memory b = bytes(s);
        bytes memory o = new bytes(to - from);
        for (uint256 i = from; i < to; i++) {
            o[i - from] = b[i];
        }
        return string(o);
    }

    /// @notice CREATE2 through the canonical proxy; a no-op when the code is already there.
    function _create2(bytes32 salt, bytes memory init) internal returns (address a) {
        a = vm.computeCreate2Address(salt, keccak256(init), CREATE2_DEPLOYER);
        if (a.code.length != 0) return a;
        (bool ok,) = CREATE2_DEPLOYER.call(abi.encodePacked(salt, init));
        require(ok && a.code.length != 0, "Deploy: CREATE2 failed");
    }
}
