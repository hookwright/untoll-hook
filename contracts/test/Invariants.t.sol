// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";

/// @title Invariants (index)
/// @notice This contract is intentionally a documentation-only index (see the header map above). The
///         real invariant targets live in test/invariant/*.invariant.sol and the property lemmas in
///         test/unit/*.t.sol. This single assertion exists so `forge test --match-path Invariants.t`
///         confirms the index compiles; it proves no protocol property by itself.
contract InvariantsIndexTest is Test {
    // REMOVED 2026-07-16: `test_indexCompiles()` was `assertTrue(true)`.
    //
    // It was the most honest of the three tautologies (it said outright that it "proves no protocol
    // property"), but it still reported a green test in the audit scope for doing nothing. The only
    // thing it actually checked was that this file compiles, which `forge build` already proves and
    // cannot silently regress: if the index stops compiling, the whole suite fails to build.
    //
    // So it is deleted rather than given a fake assertion. This contract stays as the documentation
    // index (see the header map above); the real properties live in test/invariant/*.invariant.sol
    // and test/unit/*.t.sol. Deliberately contains no tests.
}
