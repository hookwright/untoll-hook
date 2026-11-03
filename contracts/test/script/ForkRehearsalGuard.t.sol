// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {ForkRehearsal} from "../../script/ForkRehearsal.s.sol";

/// @dev Exposes the guard with the FORK_ONLY flag settable per test (vm.setEnv races across parallel tests).
contract ForkRehearsalHarness is ForkRehearsal {
    bool public flag;

    function setFlag(bool v) external {
        flag = v;
    }

    function guard() external view {
        _forkGuard();
    }

    function _forkOnlyFlag() internal view override returns (bool) {
        return flag;
    }
}

/// @notice The rehearsal script is committed on the gate branch. These tests prove it fails closed:
///         wrong chain id reverts, missing FORK_ONLY reverts, FORK_ONLY=false reverts, and only the
///         46630 fork with FORK_ONLY=true passes the guard.
contract ForkRehearsalGuardTest is Test {
    ForkRehearsalHarness internal h;

    function setUp() public {
        h = new ForkRehearsalHarness();
    }

    function test_guard_wrongChainReverts_evenWithForkOnly() public {
        h.setFlag(true);
        vm.chainId(1);
        vm.expectRevert(bytes("ForkRehearsal: wrong chain id"));
        h.guard();
    }

    function test_guard_rightChainButFlagUnsetReverts() public {
                vm.chainId(46630);
        vm.expectRevert(bytes("ForkRehearsal: FORK_ONLY=true not set"));
        h.guard();
    }

    function test_guard_rightChainButForkOnlyFalseReverts() public {
        h.setFlag(false);
        vm.chainId(46630);
        vm.expectRevert(bytes("ForkRehearsal: FORK_ONLY=true not set"));
        h.guard();
    }

    function test_guard_forkChainAndForkOnlyTruePasses() public {
        h.setFlag(true);
        vm.chainId(46630);
        h.guard();
    }
}
