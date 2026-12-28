// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {TimeLockMerkleDropH20} from "../../src/TimeLockMerkleDropH20.sol";
import {DropHandler} from "./DropHandler.sol";

/// @notice Properties that hold after every random sequence of claims, deposits, sweeps and time steps.
/// @dev The handler's vault is the shipped runtime with only the root constant replaced (see DropFixtures).
contract TimeLockMerkleDropH20InvariantTest is Test {
    uint256 private constant OPEN = 1_798_722_000;
    uint256 private constant CLOSE = 1_798_808_400;
    address private constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    DropHandler private handler;
    TimeLockMerkleDropH20 private vault;
    bytes32 private codeAtStart;

    function setUp() public {
        handler = new DropHandler();
        vault = handler.vault();
        codeAtStart = address(vault).codehash;

        // `claim` twice: it has the most outcomes to reach.
        bytes4[] memory selectors = new bytes4[](5);
        selectors[0] = DropHandler.claim.selector;
        selectors[1] = DropHandler.claim.selector;
        selectors[2] = DropHandler.passTime.selector;
        selectors[3] = DropHandler.deposit.selector;
        selectors[4] = DropHandler.sweep.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
        targetContract(address(handler));
    }

    /// @notice Every call ended as the brief says: accepted, or reverted for the stated reason.
    /// forge-config: default.invariant.runs = 256
    /// forge-config: default.invariant.depth = 100
    function invariant_everyCallEndsAsTheBriefSays() public view {
        assertEq(handler.violations(), 0, handler.lastViolation());
    }

    /// @notice The vault holds exactly what came in less what the owner swept, forced ether included.
    /// forge-config: default.invariant.runs = 256
    /// forge-config: default.invariant.depth = 100
    function invariant_balanceIsDepositsLessSweeps() public view {
        assertLe(handler.etherOut(), handler.etherIn(), "more ether left than came in");
        assertEq(address(vault).balance, handler.etherIn() - handler.etherOut(), "ether unaccounted for");
    }

    /// @notice Before expiry no sequence takes ether out.
    /// forge-config: default.invariant.runs = 256
    /// forge-config: default.invariant.depth = 100
    function invariant_noEtherLeavesBeforeExpiry() public view {
        if (handler.clock() < CLOSE) {
            assertEq(address(vault).balance, handler.etherIn(), "ether left before expiry");
        }
    }

    /// @notice The first claim of an index is final, the bitmap agrees with the record, and nothing else is set.
    /// forge-config: default.invariant.runs = 256
    /// forge-config: default.invariant.depth = 100
    function invariant_firstClaimIsFinal() public view {
        uint256 recorded;
        uint256 count = handler.indexCount();
        for (uint256 i; i < count; ++i) {
            uint256 index = handler.indices(i);
            (address who, bytes32 what, uint256 when) = handler.expected(index);
            (address claimant, bytes32 leaf, uint64 claimedAt) = vault.claimRecord(index);
            assertEq(claimant, who, "claimant changed");
            assertEq(leaf, what, "leaf changed");
            assertEq(claimedAt, when, "time changed");
            assertEq(vault.isClaimed(index), who != address(0), "bitmap and record disagree");
            if (who == address(0)) continue;
            ++recorded;
            assertGe(claimedAt, OPEN, "claimed before unlock");
            assertLt(claimedAt, CLOSE, "claimed after expiry");
        }
        assertEq(recorded, handler.accepted(), "claims and records differ in number");
    }

    /// @notice The identity, the supply, the owner and the code never change, and the window follows the clock.
    /// forge-config: default.invariant.runs = 256
    /// forge-config: default.invariant.depth = 100
    function invariant_nothingFixedEverChanges() public view {
        assertEq(address(vault).codehash, codeAtStart);
        assertEq(vault.symbol(), "TLMD20");
        assertEq(vault.totalSupply(), 0);
        assertEq(vault.owner(), OWNER);
        assertEq(block.timestamp, handler.clock(), "the handler's clock is not the chain's");
        assertEq(vault.isWindowOpen(), block.timestamp >= OPEN && block.timestamp < CLOSE);
    }

    /// @notice The invariants above are not vacuous: the handler reaches every outcome it models.
    function test_handlerReachesEveryOutcome() public {
        uint256 ok = 7; // no defect
        handler.deposit(3 ether, false);
        handler.deposit(1 ether, true);
        handler.claim(0, 0, 0, ok);
        handler.passTime(0, 0);
        assertEq(handler.clock(), OPEN - 1);
        handler.claim(0, 0, 0, ok);
        handler.passTime(1, 0);
        assertEq(handler.clock(), OPEN);
        for (uint256 defect; defect < 3; ++defect) {
            handler.claim(0, 0, 0, defect);
        }
        handler.claim(0, 0, 0, ok);
        handler.claim(1, 0, 1, ok);
        handler.passTime(0, 0);
        assertEq(handler.clock(), CLOSE - 1);
        handler.claim(2, 1, 4, ok);
        handler.sweep(0, 7);
        handler.passTime(1, 0);
        assertEq(handler.clock(), CLOSE);
        handler.claim(3, 2, 3, ok);
        handler.sweep(1, 7); // a member
        handler.sweep(0, 0); // zero address
        handler.sweep(0, 1); // the vault
        handler.sweep(0, 2); // refuses ether
        handler.sweep(0, 3); // returns half
        assertEq(address(vault).balance, 2 ether);
        handler.sweep(0, 7);
        assertEq(address(vault).balance, 0);

        assertEq(handler.violations(), 0, handler.lastViolation());
        assertEq(handler.accepted(), 2);
        assertEq(handler.paidSweeps(), 2);
        assertEq(handler.etherIn(), 6 ether);
        assertEq(handler.etherOut(), 6 ether);
        assertEq(handler.refusals(TimeLockMerkleDropH20.NotYetUnlocked.selector), 2);
        assertEq(handler.refusals(TimeLockMerkleDropH20.InvalidProof.selector), 3);
        assertEq(handler.refusals(TimeLockMerkleDropH20.AlreadyClaimed.selector), 1);
        assertEq(handler.refusals(TimeLockMerkleDropH20.DropExpired.selector), 1);
        assertEq(handler.refusals(TimeLockMerkleDropH20.NotExpired.selector), 1);
        assertEq(handler.refusals(TimeLockMerkleDropH20.NotOwner.selector), 1);
        assertEq(handler.refusals(TimeLockMerkleDropH20.InvalidRecipient.selector), 2);
        assertEq(handler.refusals(TimeLockMerkleDropH20.SweepFailed.selector), 1);
    }
}
