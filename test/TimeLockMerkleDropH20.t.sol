// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {TimeLockMerkleDropH20} from "../src/TimeLockMerkleDropH20.sol";
import {DropFixtures} from "./utils/DropFixtures.sol";

contract TimeLockMerkleDropH20Test is DropFixtures {
    uint64 private constant OPEN = 1_798_722_000;
    uint64 private constant CLOSE = 1_798_808_400;
    bytes32 private constant ROOT = 0xd6eaf8d2ae46faa767fe2d207e521857f598af24b0fc3979da7c368142b8d74a;
    address private constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    // The contract exactly as it deploys, with the production root.
    TimeLockMerkleDropH20 private drop;
    // The same runtime with only the root constant swapped for the fixture tree's root.
    TimeLockMerkleDropH20 private vault;
    address private alice;
    address payable private recipient;

    event DropClaimed(
        uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt
    );
    event Swept(address indexed to, uint256 amount);

    function setUp() public {
        drop = new TimeLockMerkleDropH20();
        _buildFixture();
        vault = _vaultWithRoot(fixtureRoot);
        alice = makeAddr("alice");
        recipient = payable(makeAddr("recipient"));
    }

    function testConfiguration() public view {
        assertEq(drop.DROP_HOUR(), 20);
        assertEq(drop.UNLOCK_AT(), OPEN);
        assertEq(drop.EXPIRES_AT(), CLOSE);
        assertEq(drop.EXPIRES_AT() - drop.UNLOCK_AT(), 1 days);
        assertEq(drop.MERKLE_ROOT(), ROOT);
        assertEq(drop.owner(), OWNER);
        assertEq(drop.symbol(), "TLMD20");
        assertEq(drop.totalSupply(), 0);
    }

    function testFixtureVaultDiffersOnlyInRoot() public view {
        assertEq(PRODUCTION_ROOT, ROOT);
        assertTrue(fixtureRoot != ROOT);
        assertEq(address(vault).code.length, address(drop).code.length);
        assertEq(vault.MERKLE_ROOT(), fixtureRoot);
        assertEq(vault.DROP_HOUR(), 20);
        assertEq(vault.UNLOCK_AT(), OPEN);
        assertEq(vault.EXPIRES_AT(), CLOSE);
        assertEq(vault.owner(), OWNER);
        // Proof lengths differ, so both paired and promoted nodes are exercised.
        assertEq(_proof(0).length, 3);
        assertEq(_proof(4).length, 1);
        for (uint256 i; i < MEMBERS; ++i) {
            assertTrue(vault.verifyLeaf(leaves[i], _proof(i)));
            assertFalse(drop.verifyLeaf(leaves[i], _proof(i)));
        }
    }

    function testFuzz_Create2AtAnyTime(uint256 timestamp) public {
        vm.warp(timestamp);
        TimeLockMerkleDropH20 deployed = new TimeLockMerkleDropH20{salt: bytes32(timestamp)}();
        assertEq(deployed.owner(), OWNER);
        assertEq(deployed.isWindowOpen(), timestamp >= OPEN && timestamp < CLOSE);
    }

    function testDeploymentDuringAndAfterWindowKeepsOriginalDates() public {
        vm.warp(OPEN);
        TimeLockMerkleDropH20 onTime = new TimeLockMerkleDropH20();
        assertTrue(onTime.isWindowOpen());

        vm.warp(CLOSE + 1);
        TimeLockMerkleDropH20 late = new TimeLockMerkleDropH20();
        assertFalse(onTime.isWindowOpen());
        assertFalse(late.isWindowOpen());
        vm.expectRevert(TimeLockMerkleDropH20.DropExpired.selector);
        late.claim(0, ROOT, new bytes32[](0));

        // Even a nonpayable recipient succeeds when there is nothing to send.
        vm.prank(OWNER);
        late.sweepAfterExpiry(payable(address(this)));
    }

    function testBeforeUnlockTimeCheckComesFirst() public {
        vm.warp(OPEN - 1);
        assertFalse(drop.isWindowOpen());
        assertFalse(vault.isWindowOpen());
        assertTrue(drop.verifyLeaf(ROOT, new bytes32[](0)));
        vm.expectRevert(TimeLockMerkleDropH20.NotYetUnlocked.selector);
        drop.claim(0, ROOT, new bytes32[](0));
        vm.expectRevert(TimeLockMerkleDropH20.NotYetUnlocked.selector);
        drop.claim(0, bytes32(0), new bytes32[](0));

        // A proof that is valid one second later is still refused.
        bytes32[] memory proof = _proof(0);
        assertTrue(vault.verifyLeaf(leaves[0], proof));
        vm.expectRevert(TimeLockMerkleDropH20.NotYetUnlocked.selector);
        vm.prank(_member(0));
        vault.claim(0, leaves[0], proof);
        _assertUnused(0);

        vm.warp(OPEN);
        vm.prank(_member(0));
        vault.claim(0, leaves[0], proof);
        _assertClaim(0, _member(0), leaves[0], OPEN);
    }

    function testClaimAtUnlockEmitsAndLeavesEthUntouched() public {
        _deposit(vault, 1 ether);
        vm.warp(OPEN);
        assertTrue(vault.isWindowOpen());
        vm.expectEmit(true, true, true, true, address(vault));
        emit DropClaimed(20, 0, alice, leaves[0], OPEN);
        vm.prank(alice);
        vault.claim(0, leaves[0], _proof(0));
        _assertClaim(0, alice, leaves[0], OPEN);
        assertEq(address(vault).balance, 1 ether);
        assertEq(vault.totalSupply(), 0);
    }

    function testEveryMemberClaimsOwnIndex() public {
        vm.warp(OPEN + 1 hours);
        for (uint256 i; i < MEMBERS; ++i) {
            vm.expectEmit(true, true, true, true, address(vault));
            emit DropClaimed(20, i, _member(i), leaves[i], OPEN + 1 hours);
            vm.prank(_member(i));
            vault.claim(i, leaves[i], _proof(i));
        }
        for (uint256 i; i < MEMBERS; ++i) {
            _assertClaim(i, _member(i), leaves[i], OPEN + 1 hours);
        }
        _assertUnused(MEMBERS);
    }

    function testLastSecondClaimPersistsThroughExpiryAndSweep() public {
        _deposit(vault, 1 ether);
        vm.warp(CLOSE - 1);
        assertTrue(vault.isWindowOpen());
        uint256 index = type(uint256).max;
        bytes32[] memory proof = _proof(4);
        vm.prank(alice);
        vault.claim(index, leaves[4], proof);
        _assertClaim(index, alice, leaves[4], CLOSE - 1);

        vm.warp(CLOSE);
        assertFalse(vault.isWindowOpen());
        assertTrue(vault.verifyLeaf(leaves[4], proof));
        vm.expectRevert(TimeLockMerkleDropH20.DropExpired.selector);
        vault.claim(0, leaves[4], proof);
        vm.expectRevert(TimeLockMerkleDropH20.DropExpired.selector);
        vault.claim(index, bytes32(0), new bytes32[](0));
        vm.prank(OWNER);
        vault.sweepAfterExpiry(recipient);
        assertEq(recipient.balance, 1 ether);
        _assertUnused(0);
        _assertClaim(index, alice, leaves[4], CLOSE - 1);
    }

    function testDuplicatePrecedesProofAndCannotOverwriteRecord() public {
        vm.warp(OPEN);
        vm.prank(alice);
        vault.claim(20, leaves[1], _proof(1));
        vm.warp(OPEN + 1);
        vm.expectRevert(TimeLockMerkleDropH20.AlreadyClaimed.selector);
        vault.claim(20, leaves[1], _proof(1));
        vm.expectRevert(TimeLockMerkleDropH20.AlreadyClaimed.selector);
        vault.claim(20, leaves[2], _proof(2));
        vm.expectRevert(TimeLockMerkleDropH20.AlreadyClaimed.selector);
        vault.claim(20, bytes32(0), new bytes32[](0));
        _assertClaim(20, alice, leaves[1], OPEN);
    }

    function testPublicRootWithEmptyProofIsNotAClaim() public {
        vm.warp(OPEN);
        bytes32[] memory none = new bytes32[](0);

        // The view keeps OpenZeppelin's exact result. The claim path needs a sibling hash.
        assertTrue(drop.verifyLeaf(ROOT, none));
        assertTrue(vault.verifyLeaf(fixtureRoot, none));
        for (uint256 i; i < 24; ++i) {
            vm.prank(alice);
            vm.expectRevert(TimeLockMerkleDropH20.InvalidProof.selector);
            drop.claim(i, ROOT, none);
            vm.prank(alice);
            vm.expectRevert(TimeLockMerkleDropH20.InvalidProof.selector);
            vault.claim(i, fixtureRoot, none);
            assertFalse(drop.isClaimed(i));
            assertFalse(vault.isClaimed(i));
        }

        // The squatting attempt does not lock out the member.
        vm.prank(_member(3));
        vault.claim(3, leaves[3], _proof(3));
        _assertClaim(3, _member(3), leaves[3], OPEN);
    }

    function testSingleLeafTreeHasNoClaimableProof() public {
        // Documented limit: when the root is itself the only leaf, the only proof is empty.
        TimeLockMerkleDropH20 single = _vaultWithRoot(leaves[0]);
        vm.warp(OPEN);
        assertTrue(single.verifyLeaf(leaves[0], new bytes32[](0)));
        vm.expectRevert(TimeLockMerkleDropH20.InvalidProof.selector);
        vm.prank(_member(0));
        single.claim(0, leaves[0], new bytes32[](0));
        assertFalse(single.isClaimed(0));
    }

    function testInvalidLeafAndTamperedProofsLeaveIndexUsable() public {
        vm.warp(OPEN);
        bytes32[] memory proof = _proof(1);
        bytes32 badLeaf = leaves[1] ^ bytes32(uint256(1));
        assertFalse(vault.verifyLeaf(badLeaf, proof));
        vm.expectRevert(TimeLockMerkleDropH20.InvalidProof.selector);
        vault.claim(1, badLeaf, proof);

        // Another member's proof does not fit this leaf.
        vm.expectRevert(TimeLockMerkleDropH20.InvalidProof.selector);
        vault.claim(1, leaves[1], _proof(4));

        // One flipped bit in any sibling.
        for (uint256 i; i < proof.length; ++i) {
            bytes32[] memory wrong = _proof(1);
            wrong[i] ^= bytes32(uint256(1));
            assertFalse(vault.verifyLeaf(leaves[1], wrong));
            vm.expectRevert(TimeLockMerkleDropH20.InvalidProof.selector);
            vault.claim(1, leaves[1], wrong);
        }

        // One sibling dropped from the end, and one appended.
        bytes32[] memory short = new bytes32[](proof.length - 1);
        bytes32[] memory long = new bytes32[](proof.length + 1);
        for (uint256 i; i < proof.length; ++i) {
            if (i < short.length) short[i] = proof[i];
            long[i] = proof[i];
        }
        vm.expectRevert(TimeLockMerkleDropH20.InvalidProof.selector);
        vault.claim(1, leaves[1], short);
        vm.expectRevert(TimeLockMerkleDropH20.InvalidProof.selector);
        vault.claim(1, leaves[1], long);

        // A proof against the production root's vault fails too: the trees differ.
        vm.expectRevert(TimeLockMerkleDropH20.InvalidProof.selector);
        drop.claim(1, leaves[1], proof);
        assertFalse(drop.isClaimed(1));

        _assertUnused(1);
        vault.claim(1, leaves[1], proof);
        _assertClaim(1, address(this), leaves[1], OPEN);
    }

    function testBitmapWordBoundaryAndLeafReuse() public {
        // Leaves are opaque, so a published leaf and proof still verify for any unused index.
        vm.warp(OPEN);
        vm.prank(alice);
        vault.claim(255, leaves[2], _proof(2));
        _assertUnused(254);
        _assertUnused(256);
        vault.claim(256, leaves[2], _proof(2));
        _assertClaim(255, alice, leaves[2], OPEN);
        _assertClaim(256, address(this), leaves[2], OPEN);
    }

    function testFuzz_ClaimIsolatedByIndex(uint256 index, address caller, uint64 offset, uint8 seed) public {
        uint64 at = OPEN + (offset % 1 days);
        uint256 member = seed % MEMBERS;
        bytes32 leaf = leaves[member];
        bytes32[] memory proof = _proof(member);
        vm.warp(at);
        assertTrue(vault.isWindowOpen());
        vm.prank(caller);
        vault.claim(index, leaf, proof);

        // Flip just the low bit, then just the lowest bit of the word number.
        uint256 neighbor = index ^ 1;
        uint256 otherWord = index ^ 256;
        _assertUnused(neighbor);
        _assertUnused(otherWord);
        vault.claim(neighbor, leaf, proof);
        vault.claim(otherWord, leaf, proof);
        _assertClaim(neighbor, address(this), leaf, at);
        _assertClaim(otherWord, address(this), leaf, at);
        _assertClaim(index, caller, leaf, at);
        vm.expectRevert(TimeLockMerkleDropH20.AlreadyClaimed.selector);
        vault.claim(index, leaf, proof);
    }

    function testFuzz_ClaimWindowBoundaries(uint256 timestamp, uint256 index, uint8 seed) public {
        uint256 member = seed % MEMBERS;
        vm.warp(timestamp);
        if (timestamp < OPEN) {
            vm.expectRevert(TimeLockMerkleDropH20.NotYetUnlocked.selector);
        } else if (timestamp >= CLOSE) {
            vm.expectRevert(TimeLockMerkleDropH20.DropExpired.selector);
        }
        vault.claim(index, leaves[member], _proof(member));
        assertEq(vault.isClaimed(index), timestamp >= OPEN && timestamp < CLOSE);
        assertEq(vault.isWindowOpen(), vault.isClaimed(index));
    }

    function testFuzz_EmptyProofNeverClaims(uint256 index, bytes32 leaf, address caller, uint64 offset) public {
        vm.warp(OPEN + (offset % 1 days));
        vm.startPrank(caller);
        vm.expectRevert(TimeLockMerkleDropH20.InvalidProof.selector);
        drop.claim(index, leaf, new bytes32[](0));
        vm.expectRevert(TimeLockMerkleDropH20.InvalidProof.selector);
        drop.claim(index, ROOT, new bytes32[](0));
        vm.expectRevert(TimeLockMerkleDropH20.InvalidProof.selector);
        vault.claim(index, leaf, new bytes32[](0));
        vm.expectRevert(TimeLockMerkleDropH20.InvalidProof.selector);
        vault.claim(index, fixtureRoot, new bytes32[](0));
        vm.stopPrank();
        assertFalse(drop.isClaimed(index));
        assertFalse(vault.isClaimed(index));
    }

    function testFuzz_ArbitraryProofIsRejected(uint256 index, bytes32 leaf, bytes32[] calldata proof) public {
        vm.warp(OPEN);
        vm.expectRevert(TimeLockMerkleDropH20.InvalidProof.selector);
        drop.claim(index, leaf, proof);
        vm.expectRevert(TimeLockMerkleDropH20.InvalidProof.selector);
        vault.claim(index, leaf, proof);
        assertFalse(drop.isClaimed(index));
        assertFalse(vault.isClaimed(index));
    }

    function testOnlyOwnerCanSweepAtExpiry() public {
        _deposit(drop, 2 ether);
        vm.warp(CLOSE - 1);
        vm.expectRevert(TimeLockMerkleDropH20.NotExpired.selector);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(recipient);

        vm.warp(CLOSE);
        // The deploying contract has no special privilege.
        vm.expectRevert(TimeLockMerkleDropH20.NotOwner.selector);
        drop.sweepAfterExpiry(recipient);
        assertEq(address(drop).balance, 2 ether);
        assertEq(recipient.balance, 0);

        vm.expectEmit(true, false, false, true, address(drop));
        emit Swept(recipient, 2 ether);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(recipient);
        assertEq(address(drop).balance, 0);
        assertEq(recipient.balance, 2 ether);
    }

    function testRejectedSweepPreservesBalanceForRetry() public {
        _deposit(drop, 1 ether);
        vm.warp(CLOSE + 1);
        vm.startPrank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH20.InvalidRecipient.selector);
        drop.sweepAfterExpiry(payable(address(0)));
        vm.expectRevert(TimeLockMerkleDropH20.InvalidRecipient.selector);
        drop.sweepAfterExpiry(payable(address(drop)));
        // This test contract has no payable receiver.
        vm.expectRevert(TimeLockMerkleDropH20.SweepFailed.selector);
        drop.sweepAfterExpiry(payable(address(this)));
        assertEq(address(drop).balance, 1 ether);
        drop.sweepAfterExpiry(recipient);
        vm.stopPrank();
        assertEq(recipient.balance, 1 ether);
        assertEq(address(drop).balance, 0);
    }

    function testReentrantOwnerIsBlockedByGuard() public {
        // Model a contract owner so the nested call also passes the owner check.
        vm.etch(OWNER, type(ReentrantOwner).runtimeCode);
        _deposit(drop, 1 ether);
        vm.warp(CLOSE);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(payable(OWNER));
        assertEq(ReentrantOwner(payable(OWNER)).nestedError(), ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        assertEq(OWNER.balance, 1 ether);
        assertEq(address(drop).balance, 0);
    }

    function testFuzz_SweepTimingAndLateDeposits(uint64 beforeExpiry, uint64 delay, uint96 amount) public {
        vm.warp(beforeExpiry % CLOSE);
        _deposit(drop, amount);
        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH20.NotExpired.selector);
        drop.sweepAfterExpiry(recipient);
        assertEq(address(drop).balance, amount);

        vm.warp(uint256(CLOSE) + delay);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(recipient);
        assertEq(recipient.balance, amount);
        assertEq(address(drop).balance, 0);

        _deposit(drop, 1 wei);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(recipient);
        assertEq(recipient.balance, uint256(amount) + 1 wei);
        assertEq(address(drop).balance, 0);
    }

    function _assertClaim(uint256 index, address expectedCaller, bytes32 expectedLeaf, uint64 expectedTime)
        private
        view
    {
        assertTrue(vault.isClaimed(index));
        (address claimant, bytes32 leaf, uint64 claimedAt) = vault.claimRecord(index);
        assertEq(claimant, expectedCaller);
        assertEq(leaf, expectedLeaf);
        assertEq(claimedAt, expectedTime);
    }

    function _assertUnused(uint256 index) private view {
        assertFalse(vault.isClaimed(index));
        (address claimant, bytes32 leaf, uint64 claimedAt) = vault.claimRecord(index);
        assertEq(claimant, address(0));
        assertEq(leaf, bytes32(0));
        assertEq(claimedAt, 0);
    }

    function _deposit(TimeLockMerkleDropH20 target, uint256 amount) private {
        vm.deal(address(this), amount);
        (bool sent,) = address(target).call{value: amount}("");
        assertTrue(sent);
    }
}

contract ReentrantOwner {
    bytes4 public nestedError;

    receive() external payable {
        TimeLockMerkleDropH20 vault = TimeLockMerkleDropH20(payable(msg.sender));
        try vault.sweepAfterExpiry(payable(address(this))) {
            revert("nested sweep succeeded");
        } catch (bytes memory reason) {
            nestedError = bytes4(reason);
        }
    }
}
