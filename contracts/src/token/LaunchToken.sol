// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ERC20Upgradeable} from "@openzeppelin/contracts-upgradeable/token/ERC20/ERC20Upgradeable.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {LaunchHookErrors} from "../interfaces/Errors.sol";

/// @title LaunchToken
/// @notice Minimal fixed-behavior ERC20, deployed once as an EIP-1167 clone target and cloned
///         per launch by TokenFactory (spec 1.1 / 1.3). Mint is gated to the hook (sole minter,
///         fair launch), there is NO owner backdoor, NO upgrade path, and mint is RENOUNCED at
///         graduation (verifiable on-chain).
/// @dev G12 (minimal code): we ASSEMBLE from OZ ERC20Upgradeable + Initializable and add ONLY the
///      custom slice: the sole-minter gate and the one-way renounce. We do not re-implement any
///      ERC20 behavior. Upgradeable base is used purely because EIP-1167 clones need an
///      initializer, NOT to introduce a proxy/upgrade path (the clone delegatecalls fixed logic;
///      there is no upgrade admin).
///
///      security-review invariant 2 (no unbacked mint) and invariant 11 (mint renounced) are the
///      properties this contract must hold: only `hook` can mint, and once `mintRenounced` is set
///      true (inside the atomic graduation flip, spec 1.5c) it can never be unset and mint reverts
///      forever.
contract LaunchToken is Initializable, ERC20Upgradeable {
    /// @notice The sole minter: the LaunchHook singleton. Set once at init, never changeable.
    address public hook;

    /// @notice Once true, mint is permanently disabled (set inside the graduation flip). One-way.
    bool public mintRenounced;

    // Clone storage cannot use immutables; name/symbol live in ERC20Upgradeable storage set at init.

    /// @dev Disable initializers on the implementation (clone target) so the master copy can never
    ///      be initialized/hijacked (standard OZ clone safety).
    constructor() {
        _disableInitializers();
    }

    /// @notice Initialize a freshly deployed clone. Callable once (Initializable).
    /// @param name_ token name
    /// @param symbol_ token symbol
    /// @param hook_ the LaunchHook singleton (the sole minter)
    function initialize(string calldata name_, string calldata symbol_, address hook_) external initializer {
        if (hook_ == address(0)) revert LaunchHookErrors.ZeroAddress();
        __ERC20_init(name_, symbol_);
        hook = hook_;
    }

    /// @notice Mint `amount` to `to`. Gated to the hook, blocked after renounce.
    /// @dev The hook mints along the curve (buys) and seeds POL at graduation, then renounces in
    ///      the same atomic flip. No other path mints, so total supply can never exceed
    ///      curve-minted + POL-seeded + disclosed pre-mint (security-review invariant 2).
    function mint(address to, uint256 amount) external {
        if (msg.sender != hook) revert LaunchHookErrors.MintNotAuthorized();
        if (mintRenounced) revert LaunchHookErrors.MintRenounced();
        _mint(to, amount);
    }

    /// @notice Burn `amount` from `from`. Gated to the hook (the curve sell path burns the cursor
    ///         back down). No user approval needed: only the hook can call, and it does so only for
    ///         tokens the swapper is selling into the curve in the same swap. Keeps supply backed
    ///         (security-review invariant 2: supply never exceeds curve-minted + pre-mint).
    /// @dev The hook is the sole authority over curve supply during bonding; this mirrors `mint`.
    ///      Post-graduation the hook no longer burns (curve OFF), so this is a bonding-phase power
    ///      exercised only inside a swap the seller initiated.
    function burnFrom(address from, uint256 amount) external {
        if (msg.sender != hook) revert LaunchHookErrors.MintNotAuthorized();
        _burn(from, amount);
    }

    /// @notice Permanently renounce mint authority. Callable ONLY by the hook, ONE-WAY.
    /// @dev Called inside the atomic graduation flip AFTER POL is seeded (spec 1.5c / invariant 3:
    ///      no reachable state has mint live and the launch part-graduated). L1: the function only
    ///      ever SETS the flag to true, so a second call is harmless (idempotent); there is no path
    ///      that ever sets it back to false, which is what makes the renounce permanent.
    function renounceMint() external {
        if (msg.sender != hook) revert LaunchHookErrors.MintNotAuthorized();
        mintRenounced = true;
    }
}
