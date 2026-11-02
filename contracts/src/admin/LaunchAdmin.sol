// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolId} from "v4-core/types/PoolId.sol";
import {LaunchHookEvents} from "../interfaces/Events.sol";
import {LaunchHookErrors} from "../interfaces/Errors.sol";

/// @title LaunchAdmin
/// @notice The crew-key two-step (S3-4) and the buyback-vault timelock (F4 / S3-3), deployed as a
///         LINKED library (round 6, EIP-170).
/// @dev ACCESS CONTROL IS UNCHANGED BY THE MOVE. A public library function is reached by
///      DELEGATECALL: msg.sender is still the original caller, the storage written is the hook's,
///      block.timestamp is the same block, and every event is emitted from the hook's address. The
///      checks below are the hook's checks moved verbatim, in the same order, with the same errors.
///      The hook passes its own immutables (deployOwner) and the launch token in as arguments.
library LaunchAdmin {
    // --- TVL caps (round 6b, EIP-170): LaunchHook.setTvlCaps body, verbatim, over one struct ---
    uint256 internal constant MAX_POOL_CAP = 1_000_000 ether;
    uint256 internal constant MAX_GLOBAL_CAP = 10_000_000 ether;
    uint256 internal constant DEFAULT_POOL_CAP = 100_000 ether;
    uint256 internal constant DEFAULT_GLOBAL_CAP = 500_000 ether;
    uint64 internal constant CAP_LOWER_WINDOW = 7 days;

    /// @dev The guardian-written caps. Zero reads as the default (an EIP-1167 clone, F2).
    ///      poolSet/globalSet: the values last written. poolBase/globalBase: the S3-2 PERMANENT
    ///      values. expiry: the instant the written caps stop binding below the permanent ones.
    struct TvlCaps {
        uint256 poolSet;
        uint256 globalSet;
        uint256 poolBase;
        uint256 globalBase;
        uint64 expiry;
    }

    function permanentCap(uint256 base, uint256 dflt) internal pure returns (uint256) {
        return base > dflt ? base : dflt;
    }

    /// @param escrowFloor the hook's escrowedTotal: a lowered global cap is floored at it.
    function setTvlCaps(TvlCaps storage c, uint256 newPoolCap, uint256 newGlobalCap, uint256 escrowFloor, address guardian)
        public
    {
        if (msg.sender != guardian) revert LaunchHookErrors.NotAuthorizedToUnpause();
        if (newPoolCap > MAX_POOL_CAP || newGlobalCap > MAX_GLOBAL_CAP) revert LaunchHookErrors.CapAboveHardLimit();
        if (newGlobalCap < escrowFloor) newGlobalCap = escrowFloor;
        // S3-2: a write at or above the permanent value is a raise and becomes permanent; a write
        // below it is a lower and expires back to the permanent value, never to itself.
        if (newPoolCap >= permanentCap(c.poolBase, DEFAULT_POOL_CAP)) c.poolBase = newPoolCap;
        if (newGlobalCap >= permanentCap(c.globalBase, DEFAULT_GLOBAL_CAP)) c.globalBase = newGlobalCap;
        c.poolSet = newPoolCap;
        c.globalSet = newGlobalCap;
        uint64 expiry = uint64(block.timestamp) + CAP_LOWER_WINDOW;
        c.expiry = expiry;
        emit LaunchHookEvents.TvlCapsSet(newPoolCap, newGlobalCap);
        emit LaunchHookEvents.TvlCapsExpiry(expiry);
    }

    uint64 internal constant BUYBACK_VAULT_DELAY = 48 hours;

    /// @dev The vault, the queued vault, and its eta. Replaces three hook state variables; the hook
    ///      keeps the three public getters (buybackVault, pendingBuybackVault, pendingBuybackVaultEta).
    struct VaultTimelock {
        address vault;
        address pending;
        uint64 eta;
    }

    /// @notice See LaunchHook.setCrewKey. First set: `owner` only. After: the current key proposes.
    function setCrewKey(
        mapping(PoolId => address) storage crewKeyOf,
        mapping(PoolId => address) storage pendingCrewKeyOf,
        PoolId poolId,
        address key,
        address launchToken,
        address owner
    ) public {
        if (key == address(0)) revert LaunchHookErrors.ZeroAddress();
        if (launchToken == address(0)) revert LaunchHookErrors.LaunchNotFound();
        address current = crewKeyOf[poolId];
        if (current == address(0) ? msg.sender != owner : msg.sender != current) {
            revert LaunchHookErrors.NotCrewKey();
        }
        if (current == address(0)) {
            crewKeyOf[poolId] = key;
            emit LaunchHookEvents.CrewKeySet(poolId, key);
            return;
        }
        pendingCrewKeyOf[poolId] = key;
        emit LaunchHookEvents.CrewKeyProposed(poolId, current, key);
    }

    /// @notice See LaunchHook.acceptCrewKey.
    function acceptCrewKey(
        mapping(PoolId => address) storage crewKeyOf,
        mapping(PoolId => address) storage pendingCrewKeyOf,
        PoolId poolId
    ) public {
        if (msg.sender != pendingCrewKeyOf[poolId] || msg.sender == address(0)) {
            revert LaunchHookErrors.NoPendingCrewKey();
        }
        crewKeyOf[poolId] = msg.sender;
        delete pendingCrewKeyOf[poolId];
        emit LaunchHookEvents.CrewKeySet(poolId, msg.sender);
    }

    /// @notice See LaunchHook.setBuybackVault. `owner` only; first set immediate only while nothing
    ///         has accrued to the buyback bucket (S3-3), every other set queues behind 48 hours.
    function setBuybackVault(VaultTimelock storage t, address vault, bool buybackAccrued, address owner) public {
        if (msg.sender != owner) revert LaunchHookErrors.NotAuthorizedToUnpause(); // owner-only
        if (vault == address(0)) revert LaunchHookErrors.ZeroAddress();
        address current = t.vault;
        if (current == address(0) && !buybackAccrued) {
            t.vault = vault;
            emit LaunchHookEvents.BuybackVaultSet(vault);
            return;
        }
        uint64 eta = uint64(block.timestamp) + BUYBACK_VAULT_DELAY;
        t.pending = vault;
        t.eta = eta;
        emit LaunchHookEvents.BuybackVaultChangeQueued(current, vault, eta);
    }

    /// @notice See LaunchHook.executeBuybackVaultChange. Anyone, once the delay has elapsed.
    function executeBuybackVaultChange(VaultTimelock storage t) public {
        address pending = t.pending;
        if (pending == address(0)) revert LaunchHookErrors.NoPendingVault();
        if (block.timestamp < t.eta) revert LaunchHookErrors.VaultChangeNotReady();
        t.vault = pending;
        t.pending = address(0);
        t.eta = 0;
        emit LaunchHookEvents.BuybackVaultSet(pending);
    }

    /// @notice See LaunchHook.cancelBuybackVaultChange. `owner` only.
    function cancelBuybackVaultChange(VaultTimelock storage t, address owner) public {
        if (msg.sender != owner) revert LaunchHookErrors.NotAuthorizedToUnpause(); // owner-only
        address pending = t.pending;
        if (pending == address(0)) revert LaunchHookErrors.NoPendingVault();
        t.pending = address(0);
        t.eta = 0;
        emit LaunchHookEvents.BuybackVaultChangeCancelled(pending);
    }
}
