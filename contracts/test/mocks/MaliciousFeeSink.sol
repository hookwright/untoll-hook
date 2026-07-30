// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {FeeSink, BuyAndBurnSink} from "../../src/interfaces/IFeeSink.sol";

/// @title MaliciousFeeSink
/// @notice An adversarial `FeeSink` for the sink-isolation properties (security-review H1 /
///         invariants 8, 15, 17). It can be armed to revert, to consume all forwarded gas, or to
///         attempt reentrancy, so the suite can prove a griefed sink NEVER bricks the swap/unlock
///         callback and NEVER flips `sinkMode` (H1). Under the accrue-only design (spec 1.8 NF1),
///         no sink is called on the swap hot path at all, so the strongest assertion the suite makes
///         is a NEGATIVE one (invariant 15): this contract's counters stay at zero on every swap.
/// @dev Modes are independently settable so a single mock covers the revert, gas-grief, and
///      reentrancy vectors.
contract MaliciousFeeSink is BuyAndBurnSink {
    enum Mode {
        Passive, // accept the deposit, do nothing hostile
        Revert, // revert on deposit (the H1 griefing vector)
        GasBomb, // consume all forwarded gas (the H1 DoS vector)
        Reenter // attempt to re-enter the caller (the reentrancy vector)
    }

    Mode public mode;
    address public reentryTarget;
    bytes public reentryCalldata;

    uint256 public depositCount; // how many times deposit() was actually reached
    uint256 public totalDeposited;

    address internal _frozenDest;
    bool internal _frozen;

    function setMode(Mode m) external {
        mode = m;
    }

    function setReentry(address target, bytes calldata data) external {
        reentryTarget = target;
        reentryCalldata = data;
    }

    /// @notice Freeze a burn destination (parity with a real BuyAndBurnSink; H1 set-once-then-frozen).
    function freeze(address dest) external {
        require(!_frozen, "already frozen");
        _frozenDest = dest;
        _frozen = true;
    }

    // --- FeeSink ---

    function deposit(address, uint256 amount) external payable override {
        depositCount += 1;
        totalDeposited += amount;

        if (mode == Mode.Revert) {
            revert("MaliciousFeeSink: forced revert");
        } else if (mode == Mode.GasBomb) {
            // Burn gas until the forwarded budget is exhausted. A gas-capped caller (H1) must
            // survive this; an uncapped caller would run out of gas.
            uint256 i;
            while (true) {
                i += 1;
                // A dummy storage write each iteration to make the loop expensive.
                assembly {
                    sstore(0x1234, i)
                }
            }
        } else if (mode == Mode.Reenter) {
            if (reentryTarget != address(0)) {
                (bool ok,) = reentryTarget.call(reentryCalldata);
                // Swallow the result: the point is to PROVE the caller's guard/isolation blocks
                // the reentrant effect, not that this call succeeds.
                ok;
            }
        }
        // Mode.Passive: accept and hold.
    }

    // --- BuyAndBurnSink views ---

    function burnDestination() external view override returns (address) {
        return _frozenDest;
    }

    function isFrozen() external view override returns (bool) {
        return _frozen;
    }

    receive() external payable {}
}
