// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {MockHookToken} from "../mocks/MockHookToken.sol";
import {Test} from "forge-std/Test.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {Hooks} from "v4-core/libraries/Hooks.sol";
import {HookMiner} from "v4-periphery/utils/HookMiner.sol";

import {LaunchHook} from "../../src/LaunchHook.sol";
import {LaunchToken} from "../../src/token/LaunchToken.sol";
import {TokenFactory} from "../../src/token/TokenFactory.sol";
import {ReputationRegistry} from "../../src/reputation/ReputationRegistry.sol";
import {ILaunchHook} from "../../src/interfaces/ILaunchHook.sol";
import {LaunchHookErrors} from "../../src/interfaces/Errors.sol";

/// @dev A minimal stand-in for the Arachnid deterministic-deployment proxy. Its behaviour is the
///      part that matters: it CREATE2s the payload, so the constructor of whatever it deploys sees
///      `msg.sender == address(this)` rather than the operator's EOA. Deploying through a contract
///      is exactly the property the real proxy has and the property the old test path lacked.
contract Create2Proxy {
    function deploy(bytes32 salt, bytes memory initcode) external returns (address addr) {
        assembly {
            addr := create2(0, add(initcode, 0x20), mload(initcode), salt)
            // Bubble the constructor's own revert data. The real Arachnid proxy swallows it; this
            // one does not, so a test can assert WHICH revert a failed construction produced.
            if iszero(addr) {
                returndatacopy(0, 0, returndatasize())
                revert(0, returndatasize())
            }
        }
    }
}

contract DeployPathTest is Test, Deployers {
    Create2Proxy internal proxy;

    address internal treasury = address(0x7EA);
    address internal pauseGuardian = address(0x9A4D);
    /// @dev Stands in for the operator EOA, 0x8E70ae905786Bb398039Ac5119FAd35710192820 on 46630.
    address internal operator = address(0x09E4A704);
    address internal stranger = address(0xBADBAD);

    uint160 internal constant PERMS = uint160(
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG
            | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
            | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
    );

    function setUp() public {
        deployFreshManagerAndRouters();
        proxy = new Create2Proxy();
    }

    /// @dev Mine and deploy exactly as `script/Deploy.s.sol` does: args include the explicit owner,
    ///      the miner is pointed at the CREATE2 deployer, and the deployment goes THROUGH it.
    function _deployThroughCreate2(address deployOwner) internal returns (LaunchHook hook) {
        bytes memory args = abi.encode(IPoolManager(address(manager)), treasury, pauseGuardian, deployOwner);
        (address mined, bytes32 salt) = HookMiner.find(address(proxy), PERMS, type(LaunchHook).creationCode, args);

        address deployed = proxy.deploy(salt, abi.encodePacked(type(LaunchHook).creationCode, args));

        // The mined address is the whole reason CREATE2 is mandatory: its low bits ARE the
        // permission bitmap. If this ever drifts, v4 rejects the hook at pool initialization.
        assertEq(deployed, mined, "deployed address must equal the mined address");
        assertEq(uint160(deployed) & Hooks.ALL_HOOK_MASK, PERMS, "address must encode the permission bits");

        hook = LaunchHook(deployed);
    }

    /// THE REGRESSION TEST. Deploy through CREATE2 the way the script does, then wire the factory
    /// the way the script does. Before the fix this reverted `NotAuthorizedToUnpause()`, because
    /// `deployOwner` had been set to the CREATE2 proxy.
    function test_deployedThroughCreate2_ownerCanWireFactory() public {
        LaunchHook hook = _deployThroughCreate2(operator);

        // The constructor must NOT have inferred ownership from its caller.
        assertEq(hook.deployOwner(), operator, "deployOwner must be the passed owner");
        assertTrue(hook.deployOwner() != address(proxy), "deployOwner must not be the CREATE2 deployer");

        address tokenImpl = address(new LaunchToken());
        TokenFactory factory =
            new TokenFactory(IPoolManager(address(manager)), ILaunchHook(address(hook)), tokenImpl, 0, treasury);

        vm.prank(operator);
        hook.setFactory(address(factory));

        assertEq(hook.factory(), address(factory), "the factory must be wired after a real deploy");
    }

    /// The same for `setHookToken`, the other `deployOwner`-gated wire. Model B needs it and it was
    /// bricked by the identical mechanism.
    function test_deployedThroughCreate2_ownerCanWireHookToken() public {
        LaunchHook hook = _deployThroughCreate2(operator);
        address fakeHookToken = address(new MockHookToken());

        vm.prank(operator);
        hook.setHookToken(fakeHookToken);

        assertEq(address(hook.hookToken()), fakeHookToken);
    }

    /// Ownership did not become permissive in the fix: it moved, it did not widen. Neither the
    /// CREATE2 deployer nor an arbitrary caller may wire anything.
    function test_deployedThroughCreate2_nonOwnerCannotWire() public {
        LaunchHook hook = _deployThroughCreate2(operator);

        vm.prank(stranger);
        vm.expectRevert(LaunchHookErrors.NotAuthorizedToUnpause.selector);
        hook.setFactory(address(0xF00D));

        // The CREATE2 deployer itself is now just another stranger. It used to be the owner.
        vm.prank(address(proxy));
        vm.expectRevert(LaunchHookErrors.NotAuthorizedToUnpause.selector);
        hook.setFactory(address(0xF00D));

        assertEq(hook.factory(), address(0), "no unauthorized wire may land");
    }

    /// A zero owner is rejected rather than silently producing a hook nobody can wire, which is the
    /// same brick with a different cause (Anderson, fail-safe defaults).
    ///
    /// @dev The address must be MINED even for this. `BaseHook`'s constructor validates the hook's
    ///      own address bits before our zero-address check can run, so a plain `new LaunchHook(...)`
    ///      reverts `HookAddressNotValid` at a random address and would prove nothing about the
    ///      owner check. Mining first is what makes the assertion actually reach it.
    function test_zeroDeployOwnerReverts() public {
        bytes memory args = abi.encode(IPoolManager(address(manager)), treasury, pauseGuardian, address(0));
        (, bytes32 salt) = HookMiner.find(address(proxy), PERMS, type(LaunchHook).creationCode, args);

        vm.expectRevert(LaunchHookErrors.ZeroAddress.selector);
        proxy.deploy(salt, abi.encodePacked(type(LaunchHook).creationCode, args));
    }

    /// GATE 4, ASSERTED IN CODE. The registry ships with the deploy, is immutable, has exactly one
    /// writer, and that writer is the factory. `test/unit/ReputationRegistry.t.sol` covers the
    /// access control in depth; this pins that the DEPLOY produces the wired shape.
    function test_deployProducesWiredRegistry() public {
        LaunchHook hook = _deployThroughCreate2(operator);
        address tokenImpl = address(new LaunchToken());
        TokenFactory factory =
            new TokenFactory(IPoolManager(address(manager)), ILaunchHook(address(hook)), tokenImpl, 0, treasury);

        ReputationRegistry registry = factory.registry();
        assertTrue(address(registry) != address(0), "the registry must exist after the deploy");
        assertEq(registry.factory(), address(factory), "TokenFactory must be the registry's sole writer");

        // The clock starts on the first WRITE, not on deploy. A registry deployed with no launches
        // is an empty mapping, and this asserts that plainly rather than treating deploy as the win.
        assertEq(registry.totalLaunches(), 0, "a freshly deployed registry has no history");
        assertEq(registry.totalBinds(), 0, "a freshly deployed registry has no history");
    }
}
