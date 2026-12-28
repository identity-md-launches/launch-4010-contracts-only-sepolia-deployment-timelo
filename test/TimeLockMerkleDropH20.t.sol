// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {TimeLockMerkleDropH20} from "../src/TimeLockMerkleDropH20.sol";

contract TimeLockMerkleDropH20Test is Test {
    uint64 private constant OPEN = 1_798_722_000;
    uint64 private constant CLOSE = 1_798_808_400;
    bytes32 private constant ROOT = 0xd6eaf8d2ae46faa767fe2d207e521857f598af24b0fc3979da7c368142b8d74a;
    address private constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    TimeLockMerkleDropH20 private drop;
    address private alice;
    address payable private recipient;

    event DropClaimed(
        uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt
    );
    event Swept(address indexed to, uint256 amount);

    function setUp() public {
        drop = new TimeLockMerkleDropH20();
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
        assertTrue(drop.verifyLeaf(ROOT, new bytes32[](0)));
        vm.expectRevert(TimeLockMerkleDropH20.NotYetUnlocked.selector);
        drop.claim(0, ROOT, new bytes32[](0));
        vm.expectRevert(TimeLockMerkleDropH20.NotYetUnlocked.selector);
        drop.claim(0, bytes32(0), new bytes32[](0));
        _assertUnused(0);
    }

    function testClaimAtUnlockEmitsAndLeavesEthUntouched() public {
        _deposit(1 ether);
        vm.warp(OPEN);
        assertTrue(drop.isWindowOpen());
        vm.expectEmit(true, true, true, true, address(drop));
        emit DropClaimed(20, 0, alice, ROOT, OPEN);
        vm.prank(alice);
        drop.claim(0, ROOT, new bytes32[](0));
        _assertClaim(0, alice, OPEN);
        assertEq(address(drop).balance, 1 ether);
        assertEq(drop.totalSupply(), 0);
    }

    function testLastSecondClaimPersistsThroughExpiryAndSweep() public {
        _deposit(1 ether);
        vm.warp(CLOSE - 1);
        assertTrue(drop.isWindowOpen());
        uint256 index = type(uint256).max;
        vm.prank(alice);
        drop.claim(index, ROOT, new bytes32[](0));
        _assertClaim(index, alice, CLOSE - 1);

        vm.warp(CLOSE);
        assertFalse(drop.isWindowOpen());
        assertTrue(drop.verifyLeaf(ROOT, new bytes32[](0)));
        vm.expectRevert(TimeLockMerkleDropH20.DropExpired.selector);
        drop.claim(0, ROOT, new bytes32[](0));
        vm.expectRevert(TimeLockMerkleDropH20.DropExpired.selector);
        drop.claim(index, bytes32(0), new bytes32[](0));
        vm.prank(OWNER);
        drop.sweepAfterExpiry(recipient);
        _assertUnused(0);
        _assertClaim(index, alice, CLOSE - 1);
    }

    function testDuplicatePrecedesProofAndCannotOverwriteRecord() public {
        vm.warp(OPEN);
        vm.prank(alice);
        drop.claim(20, ROOT, new bytes32[](0));
        vm.warp(OPEN + 1);
        vm.expectRevert(TimeLockMerkleDropH20.AlreadyClaimed.selector);
        drop.claim(20, ROOT, new bytes32[](0));
        vm.expectRevert(TimeLockMerkleDropH20.AlreadyClaimed.selector);
        drop.claim(20, bytes32(0), new bytes32[](0));
        _assertClaim(20, alice, OPEN);
    }

    function testInvalidLeafAndInvalidSiblingLeaveIndexUsable() public {
        vm.warp(OPEN);
        bytes32 badLeaf = ROOT ^ bytes32(uint256(1));
        assertFalse(drop.verifyLeaf(badLeaf, new bytes32[](0)));
        vm.expectRevert(TimeLockMerkleDropH20.InvalidProof.selector);
        drop.claim(1, badLeaf, new bytes32[](0));

        bytes32[] memory proof = new bytes32[](1);
        proof[0] = badLeaf;
        assertFalse(drop.verifyLeaf(ROOT, proof));
        vm.expectRevert(TimeLockMerkleDropH20.InvalidProof.selector);
        drop.claim(1, ROOT, proof);
        _assertUnused(1);
        drop.claim(1, ROOT, new bytes32[](0));
        _assertClaim(1, address(this), OPEN);
    }

    function testBitmapWordBoundaryAndLeafReuse() public {
        vm.warp(OPEN);
        vm.prank(alice);
        drop.claim(255, ROOT, new bytes32[](0));
        _assertUnused(254);
        _assertUnused(256);
        drop.claim(256, ROOT, new bytes32[](0));
        _assertClaim(255, alice, OPEN);
        _assertClaim(256, address(this), OPEN);
    }

    function testFuzz_ClaimIsolatedByIndex(uint256 index, address caller, uint64 offset) public {
        uint64 at = OPEN + (offset % 1 days);
        vm.warp(at);
        assertTrue(drop.isWindowOpen());
        vm.prank(caller);
        drop.claim(index, ROOT, new bytes32[](0));

        // Flip just the low bit, then just the lowest bit of the word number.
        uint256 neighbor = index ^ 1;
        uint256 otherWord = index ^ 256;
        _assertUnused(neighbor);
        _assertUnused(otherWord);
        drop.claim(neighbor, ROOT, new bytes32[](0));
        drop.claim(otherWord, ROOT, new bytes32[](0));
        _assertClaim(neighbor, address(this), at);
        _assertClaim(otherWord, address(this), at);
        _assertClaim(index, caller, at);
        vm.expectRevert(TimeLockMerkleDropH20.AlreadyClaimed.selector);
        drop.claim(index, ROOT, new bytes32[](0));
    }

    function testOnlyOwnerCanSweepAtExpiry() public {
        _deposit(2 ether);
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
        _deposit(1 ether);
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
        _deposit(1 ether);
        vm.warp(CLOSE);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(payable(OWNER));
        assertEq(ReentrantOwner(payable(OWNER)).nestedError(), ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        assertEq(OWNER.balance, 1 ether);
        assertEq(address(drop).balance, 0);
    }

    function testFuzz_SweepTimingAndLateDeposits(uint64 beforeExpiry, uint64 delay, uint96 amount) public {
        vm.warp(beforeExpiry % CLOSE);
        _deposit(amount);
        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH20.NotExpired.selector);
        drop.sweepAfterExpiry(recipient);
        assertEq(address(drop).balance, amount);

        vm.warp(uint256(CLOSE) + delay);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(recipient);
        assertEq(recipient.balance, amount);
        assertEq(address(drop).balance, 0);

        _deposit(1 wei);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(recipient);
        assertEq(recipient.balance, uint256(amount) + 1 wei);
        assertEq(address(drop).balance, 0);
    }

    function _assertClaim(uint256 index, address expectedCaller, uint64 expectedTime) private view {
        assertTrue(drop.isClaimed(index));
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(index);
        assertEq(claimant, expectedCaller);
        assertEq(leaf, ROOT);
        assertEq(claimedAt, expectedTime);
    }

    function _assertUnused(uint256 index) private view {
        assertFalse(drop.isClaimed(index));
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(index);
        assertEq(claimant, address(0));
        assertEq(leaf, bytes32(0));
        assertEq(claimedAt, 0);
    }

    function _deposit(uint256 amount) private {
        vm.deal(address(this), amount);
        (bool sent,) = address(drop).call{value: amount}("");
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
