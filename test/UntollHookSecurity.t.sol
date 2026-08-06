// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "../src/UntollHookSecurityExtensions.sol";

contract UntollHookSecurityTest is Test {
    function testGraduationStateTransition() public pure {
        UntollHookSecurityExtensions.validateGraduationTransition(false, true);
    }

    function testFailInvalidGraduationRevert() public pure {
        UntollHookSecurityExtensions.validateGraduationTransition(true, false);
    }
}
