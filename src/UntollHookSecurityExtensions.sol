// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

library UntollHookSecurityExtensions {
    error GraduationStateTransitionFailed();
    error PerBlockLimitExceeded();

    struct HookState {
        bool isGraduated;
        uint256 blockVolume;
        uint256 lastBlockNumber;
    }

    function validateGraduationTransition(bool currentlyGraduated, bool targetGraduated) internal pure {
        if (currentlyGraduated && !targetGraduated) {
            revert GraduationStateTransitionFailed();
        }
    }

    function checkBlockLimit(HookState storage state, uint256 swapAmount, uint256 maxBlockLimit) internal {
        if (block.number > state.lastBlockNumber) {
            state.lastBlockNumber = block.number;
            state.blockVolume = 0;
        }

        if (state.blockVolume + swapAmount > maxBlockLimit) {
            revert PerBlockLimitExceeded();
        }

        state.blockVolume += swapAmount;
    }
}
