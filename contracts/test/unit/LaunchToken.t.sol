// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {LaunchToken} from "../../src/token/LaunchToken.sol";
import {LaunchHookErrors} from "../../src/interfaces/Errors.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";

contract LaunchTokenTest is Test {
    address internal impl;
    LaunchToken internal token;

    address internal hook = address(0x400C); // stands in for the hook (sole minter)
    address internal alice = address(0xA11CE);

    function setUp() public {
        impl = address(new LaunchToken());
        // Clone + init like the factory does, with `hook` as the sole minter.
        token = LaunchToken(Clones.clone(impl));
        token.initialize("Meme", "MEME", hook);
    }

    // --- sole-minter gate (invariant 2) ---

    function test_onlyHookCanMint() public {
        vm.prank(alice);
        vm.expectRevert(LaunchHookErrors.MintNotAuthorized.selector);
        token.mint(alice, 1e18);
    }

    function test_hookCanMint() public {
        vm.prank(hook);
        token.mint(alice, 5e18);
        assertEq(token.balanceOf(alice), 5e18);
        assertEq(token.totalSupply(), 5e18);
    }

    function test_onlyHookCanBurn() public {
        vm.prank(hook);
        token.mint(alice, 5e18);
        vm.prank(alice);
        vm.expectRevert(LaunchHookErrors.MintNotAuthorized.selector);
        token.burnFrom(alice, 1e18);
    }

    function test_hookBurn_reducesSupply() public {
        vm.startPrank(hook);
        token.mint(alice, 5e18);
        token.burnFrom(alice, 2e18);
        vm.stopPrank();
        assertEq(token.totalSupply(), 3e18);
    }

    // --- one-way renounce (invariant 11) ---

    function test_renounce_blocksFurtherMint() public {
        vm.startPrank(hook);
        token.mint(alice, 1e18);
        token.renounceMint();
        assertTrue(token.mintRenounced());
        vm.expectRevert(LaunchHookErrors.MintRenounced.selector);
        token.mint(alice, 1e18); // no mint after renounce, ever
        vm.stopPrank();
    }

    function test_renounce_onlyHook() public {
        vm.prank(alice);
        vm.expectRevert(LaunchHookErrors.MintNotAuthorized.selector);
        token.renounceMint();
    }

    function test_renounce_isOneWay() public {
        vm.startPrank(hook);
        token.renounceMint();
        // There is NO un-renounce path; mintRenounced stays true and mint stays blocked forever.
        assertTrue(token.mintRenounced());
        vm.expectRevert(LaunchHookErrors.MintRenounced.selector);
        token.mint(alice, 1);
        vm.stopPrank();
    }

    // --- clone-master safety: the implementation cannot be initialized/hijacked ---

    function test_implementation_cannotBeInitialized() public {
        vm.expectRevert(); // OZ Initializable: initializers disabled on the master copy
        LaunchToken(impl).initialize("X", "X", hook);
    }

    function test_initialize_rejectsZeroHook() public {
        LaunchToken fresh = LaunchToken(Clones.clone(impl));
        vm.expectRevert(LaunchHookErrors.ZeroAddress.selector);
        fresh.initialize("X", "X", address(0));
    }

    // --- fuzz: supply is exactly the net of mints minus burns (backs invariant 2) ---

    function testFuzz_supplyAccounting(uint128 mintAmt, uint128 burnAmt) public {
        vm.assume(burnAmt <= mintAmt);
        vm.startPrank(hook);
        token.mint(alice, mintAmt);
        token.burnFrom(alice, burnAmt);
        vm.stopPrank();
        assertEq(token.totalSupply(), uint256(mintAmt) - burnAmt);
    }
}
