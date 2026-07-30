// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {TokenFactory} from "../../src/token/TokenFactory.sol";
import {LaunchToken} from "../../src/token/LaunchToken.sol";
import {ILaunchHook} from "../../src/interfaces/ILaunchHook.sol";
import {LaunchHookErrors} from "../../src/interfaces/Errors.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";

/// @dev A tiny factory subclass exposing _validate for direct unit testing, so the fail-safe guards
///      (Security Engineering: fail-safe defaults) are provable without a live PoolManager.
contract FactoryHarness is TokenFactory {
    constructor(IPoolManager pm, ILaunchHook h, address tokenImpl, uint256 fee, address treas)
        TokenFactory(pm, h, tokenImpl, fee, treas)
    {}

    function exposed_validate(ILaunchHook.LaunchParams calldata p) external pure {
        _validate(p);
    }
}

contract TokenFactoryTest is Test {
    FactoryHarness internal factory;
    address internal tokenImpl;
    address internal treasury = address(0x7);
    address internal creator = address(0xC0FFEE);

    function setUp() public {
        tokenImpl = address(new LaunchToken());
        // A non-zero placeholder for the PoolManager + hook; _validate never calls them, and the
        // constructor only checks they are non-zero (fail-safe default).
        factory = new FactoryHarness(
            IPoolManager(address(0xBEEF)), ILaunchHook(address(0xCAFE)), tokenImpl, 0.01 ether, treasury
        );
    }

    function _validParams() internal view returns (ILaunchHook.LaunchParams memory p) {
        p.creator = creator;
        p.graduationTarget = 10 ether;
        p.curveSupply = 1_000_000 ether;
        p.snipeWindow = 20;
        p.tradeFeeBps = 100;
        p.snipeStartBps = 500;
        p.perWalletCapBps = 100;
        p.creatorAllocationBps = 0;
        p.bucketBps = [uint16(3500), 3000, 2500, 1000];
    }

    function test_validate_acceptsGoodParams() public view {
        factory.exposed_validate(_validParams());
    }

    function test_validate_rejectsZeroCreator() public {
        ILaunchHook.LaunchParams memory p = _validParams();
        p.creator = address(0);
        vm.expectRevert(LaunchHookErrors.ZeroAddress.selector);
        factory.exposed_validate(p);
    }

    function test_validate_rejectsZeroTarget() public {
        ILaunchHook.LaunchParams memory p = _validParams();
        p.graduationTarget = 0;
        vm.expectRevert(LaunchHookErrors.InvalidGraduationTarget.selector);
        factory.exposed_validate(p);
    }

    function test_validate_rejectsZeroCurveSupply() public {
        ILaunchHook.LaunchParams memory p = _validParams();
        p.curveSupply = 0;
        vm.expectRevert(LaunchHookErrors.InvalidCurveParams.selector);
        factory.exposed_validate(p);
    }

    function test_validate_enforces10PctTeamCap() public {
        // Manifest lock: 10% max long-locked team allocation. >1000 bps must revert.
        ILaunchHook.LaunchParams memory p = _validParams();
        p.creatorAllocationBps = 1001;
        vm.expectRevert(LaunchHookErrors.InvalidCreatorAllocation.selector);
        factory.exposed_validate(p);
    }

    function testFuzz_validate_bucketMustSum10000(uint16 b0, uint16 b1, uint16 b2, uint16 b3) public {
        ILaunchHook.LaunchParams memory p = _validParams();
        p.bucketBps = [b0, b1, b2, b3];
        uint256 sum = uint256(b0) + b1 + b2 + b3;
        if (sum != 10_000) {
            vm.expectRevert(LaunchHookErrors.InvalidBucketSplit.selector);
            factory.exposed_validate(p);
        } else {
            factory.exposed_validate(p); // exact sum: accepted
        }
    }

    // --- deterministic clone address prediction matches the actual clone ---

    function test_predictToken_matchesClone() public {
        address predicted = factory.predictToken(creator, "Meme", "MEME");
        bytes32 salt = keccak256(abi.encode(creator, "Meme", "MEME"));
        address actual = Clones.predictDeterministicAddress(tokenImpl, salt, address(factory));
        assertEq(predicted, actual);
    }
}
