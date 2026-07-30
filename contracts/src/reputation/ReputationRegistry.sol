// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title ReputationRegistry
/// @notice The durable reputation graph: who referred whom, and who has launched. Deliberately its
///         own contract, so the graph outlives any single hook deployment.
///
/// @dev EXTRACTED 2026-07-19 from `LaunchHook` (`referrerOf` and `bindReferrer`), against the four
///      constraints ratified in AMENDED_HANDOFF_2026-07-16 section 5.4: its own contract, immutable,
///      `TokenFactory` as sole writer, no admin, no registrar role. All four are structural here, not
///      conventions: there is no owner, no admin, no setter, no pause, no upgrade path, and exactly
///      one address that can write, welded in at construction.
///
///      WHY THIS IS A CORRECTNESS FIX, NOT A NICE-TO-HAVE. The handoff's argument was about hook
///      versions: under a singleton the aged graph is trapped inside a non-upgradeable hook, so
///      shipping a v2 hook resets the moat to zero. There is a sharper version. Ratified spec section
///      1.1 was amended to ONE HOOK CLONE PER LAUNCH, and `referrerOf` was a mapping inside the hook.
///      Under clone-per-launch the graph would not merely reset on a v2, it would NEVER ACCUMULATE
///      ACROSS LAUNCHES AT ALL, because each clone carries its own storage and therefore its own
///      mapping. A "reputation graph" that resets every launch is not a graph. The extraction is
///      correct under both architectures, which is why it is safe to land before that question is
///      settled (see the report: the code currently implements the SINGLETON, not clone-per-launch).
///
///      WHAT THIS DOES NOT DO, STATED PLAINLY. The referral bind DOES NOT PAY. Nothing in this
///      contract, and nothing that reads it, touches a fee, trade, or accrual path; verified in code
///      before the cut and unchanged by it. This moves a bind. It does not wire a payout, and no
///      payout is implied.
///
///      AND THE CLOCK STARTS ON THE FIRST WRITE, NOT ON DEPLOY. The councils framed deploying this
///      as the win ("starts the age clock"). A registry deployed with no launches is an empty
///      mapping. Age accrues from the first real bind and the first real launch, and until then this
///      contract is a commitment, not an asset.
contract ReputationRegistry {
    /// @notice Thrown when any address other than the factory attempts a write.
    error NotFactory();
    /// @notice Thrown on a zero factory at construction, or a zero party on a write.
    error ZeroAddress();
    /// @notice Thrown when a referred address already has a first-touch referrer.
    error AlreadyReferred();
    /// @notice Thrown when the referred address and the referrer are the same account.
    error SelfReferral();

    event ReferrerBound(address indexed referred, address indexed referrer);
    event LaunchRecorded(address indexed creator, uint256 creatorTotal, uint256 protocolTotal);

    /// @notice THE ONLY WRITER. Immutable, set at construction, with no setter anywhere. This is the
    ///         "no registrar role" constraint in its strongest form: there is no role to grant, so
    ///         there is nothing to grant it to and no admin to grant it.
    address public immutable factory;

    /// @notice First-touch referral binding, global and non-rebindable. address(0) == unbound.
    mapping(address => address) public referrerOf;

    /// @notice Launches created per address, accumulated across every launch, for the life of the
    ///         protocol and independent of any hook version.
    mapping(address => uint256) public launchesCreated;

    /// @notice How many addresses have ever been bound to a referrer.
    uint256 public totalBinds;

    /// @notice How many launches have ever been recorded.
    uint256 public totalLaunches;

    constructor(address _factory) {
        if (_factory == address(0)) revert ZeroAddress();
        factory = _factory;
    }

    modifier onlyFactory() {
        if (msg.sender != factory) revert NotFactory();
        _;
    }

    /// @notice Bind `referred` to `referrer` on first touch. Non-rebindable, self-referral rejected.
    ///
    /// @dev NF6 (no front-run) is preserved through the factory rather than by reading `msg.sender`
    ///      here. `TokenFactory.bindReferrer` is the only caller and it passes ITS OWN `msg.sender`
    ///      as `referred`, so the referrer value still rides in the referred user's own signed
    ///      transaction and no third party can bind a referrer against another account. That
    ///      indirection is forced by the sole-writer constraint: the user cannot call this directly,
    ///      because then the user would be a writer.
    function bindReferrer(address referred, address referrer) external onlyFactory {
        if (referred == address(0) || referrer == address(0)) revert ZeroAddress();
        if (referred == referrer) revert SelfReferral();
        if (referrerOf[referred] != address(0)) revert AlreadyReferred();
        referrerOf[referred] = referrer;
        unchecked {
            ++totalBinds;
        }
        emit ReferrerBound(referred, referrer);
    }

    /// @notice Record that `creator` launched a token. Monotonic; there is no decrement path.
    /// @dev This is the write that makes the graph AGE ACROSS LAUNCHES, which is the property the
    ///      extraction exists for. Under clone-per-launch an in-hook counter would restart at one
    ///      every time; here it accumulates.
    function recordLaunch(address creator) external onlyFactory {
        if (creator == address(0)) revert ZeroAddress();
        uint256 creatorTotal;
        unchecked {
            creatorTotal = ++launchesCreated[creator];
            ++totalLaunches;
        }
        emit LaunchRecorded(creator, creatorTotal, totalLaunches);
    }
}
