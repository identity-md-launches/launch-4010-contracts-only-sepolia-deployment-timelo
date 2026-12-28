// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {TimeLockMerkleDropH20} from "../../src/TimeLockMerkleDropH20.sol";
import {DropFixtures} from "../utils/DropFixtures.sol";
import {ForcedSender} from "./DropHandler.sol";
import {WalletGas} from "./WalletGas.sol";

/// @dev Does real work on receipt: two storage writes and an event.
contract LedgerRecipient {
    uint256 public total;
    uint256 public payments;

    event Received(address indexed from, uint256 amount);

    receive() external payable {
        total += msg.value;
        ++payments;
        emit Received(msg.sender, msg.value);
    }
}

/// @dev Uses its turn inside a sweep to try a claim and a second sweep.
contract IntrudingRecipient {
    uint256 private immutable index;
    bytes32 private immutable leaf;
    bytes32[] private proof;

    bool public ran;
    bytes4 public claimError;
    bytes4 public sweepError;

    constructor(uint256 index_, bytes32 leaf_, bytes32[] memory proof_) {
        index = index_;
        leaf = leaf_;
        proof = proof_;
    }

    receive() external payable {
        TimeLockMerkleDropH20 vault = TimeLockMerkleDropH20(payable(msg.sender));
        ran = true;
        try vault.claim(index, leaf, proof) {}
        catch (bytes memory reason) {
            claimError = bytes4(reason);
        }
        try vault.sweepAfterExpiry(payable(address(this))) {}
        catch (bytes memory reason) {
            sweepError = bytes4(reason);
        }
    }
}

/// @notice Inputs, callers and gas limits the main suite does not use.
contract TimeLockMerkleDropH20AdversarialTest is DropFixtures, WalletGas {
    uint256 private constant OPEN = 1_798_722_000;
    uint256 private constant CLOSE = 1_798_808_400;
    address private constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    TimeLockMerkleDropH20 private drop;
    TimeLockMerkleDropH20 private vault;
    address private stranger;
    address payable private recipient;

    function setUp() public {
        drop = new TimeLockMerkleDropH20();
        _buildFixture();
        vault = _vaultWithRoot(fixtureRoot);
        stranger = makeAddr("stranger");
        recipient = payable(makeAddr("recipient"));
    }

    // ------------------------------------------------------------------ claims

    /// @notice All four boundary seconds, with everything else about the claim valid.
    function test_claimAtEachBoundarySecond() public {
        bytes32[] memory proof = _proof(2);

        vm.warp(OPEN - 1);
        vm.expectRevert(TimeLockMerkleDropH20.NotYetUnlocked.selector);
        vault.claim(1, leaves[2], proof);

        vm.warp(OPEN);
        vault.claim(1, leaves[2], proof);
        assertTrue(vault.isClaimed(1));

        vm.warp(CLOSE - 1);
        vault.claim(2, leaves[2], proof);
        assertTrue(vault.isClaimed(2));

        vm.warp(CLOSE);
        vm.expectRevert(TimeLockMerkleDropH20.DropExpired.selector);
        vault.claim(3, leaves[2], proof);
        assertFalse(vault.isClaimed(3));
    }

    /// @notice Trees of every size from two leaves up, any member, caller, index and time in the window.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_anyMemberOfAnyTreeClaimsOnce(
        bytes32 seed,
        uint256 size,
        uint256 position,
        uint256 index,
        address caller,
        uint256 at
    ) public {
        (TimeLockMerkleDropH20 tree, bytes32 leaf, bytes32[] memory proof) = _randomTree(seed, size, position);
        at = bound(at, OPEN, CLOSE - 1);
        vm.warp(at);
        assertTrue(tree.verifyLeaf(leaf, proof));
        vm.prank(caller);
        tree.claim(index, leaf, proof);

        (address claimant, bytes32 storedLeaf, uint64 claimedAt) = tree.claimRecord(index);
        assertEq(claimant, caller);
        assertEq(storedLeaf, leaf);
        assertEq(claimedAt, at);

        vm.warp(CLOSE - 1);
        vm.prank(caller);
        vm.expectRevert(TimeLockMerkleDropH20.AlreadyClaimed.selector);
        tree.claim(index, leaf, proof);
        vm.expectRevert(TimeLockMerkleDropH20.AlreadyClaimed.selector);
        tree.claim(index, leaf, proof);
        (,, uint64 stillClaimedAt) = tree.claimRecord(index);
        assertEq(stillClaimedAt, at);
    }

    /// @notice One flipped bit anywhere in the leaf or the proof is refused and leaves the index free.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_oneFlippedBitIsRefused(
        bytes32 seed,
        uint256 size,
        uint256 position,
        uint256 index,
        uint256 word,
        uint8 bit
    ) public {
        (TimeLockMerkleDropH20 tree, bytes32 leaf, bytes32[] memory proof) = _randomTree(seed, size, position);
        vm.warp(OPEN);
        bytes32 mask = bytes32(uint256(1) << bit);
        word = bound(word, 0, proof.length);

        if (word == proof.length) leaf ^= mask;
        else proof[word] ^= mask;
        assertFalse(tree.verifyLeaf(leaf, proof));
        vm.expectRevert(TimeLockMerkleDropH20.InvalidProof.selector);
        tree.claim(index, leaf, proof);
        assertFalse(tree.isClaimed(index));

        if (word == proof.length) leaf ^= mask;
        else proof[word] ^= mask;
        tree.claim(index, leaf, proof);
        assertTrue(tree.isClaimed(index));
    }

    /// @notice A path much longer than any real tree needs still claims.
    function test_veryLongProofClaims() public {
        bytes32 leaf = keccak256("deep leaf");
        bytes32[] memory proof = new bytes32[](256);
        bytes32 root = leaf;
        for (uint256 i; i < proof.length; ++i) {
            proof[i] = keccak256(abi.encode("sibling", i));
            root = _hashPair(root, proof[i]);
        }
        TimeLockMerkleDropH20 deep = _vaultWithRoot(root);
        vm.warp(OPEN);
        deep.claim(0, leaf, proof);
        assertTrue(deep.isClaimed(0));
    }

    /// @notice A full word of claims shares one bitmap slot and the next index starts another.
    function test_claimsArePackedIntoABitmap() public {
        vm.warp(OPEN);
        bytes32[] memory proof = _proof(0);
        bytes32[] memory first = _slotsWrittenBy(0, proof);
        bytes32 word;
        for (uint256 index = 1; index < 256; ++index) {
            bytes32[] memory slots = _slotsWrittenBy(index, proof);
            (uint256 shared, bytes32 slot) = _shared(first, slots);
            assertEq(shared, 1, "an index in the same word does not share exactly one slot");
            if (index == 1) word = slot;
            assertEq(slot, word);
        }
        assertEq(uint256(vm.load(address(vault), word)), type(uint256).max, "256 claims do not fill the word");

        (uint256 sharedWithNext,) = _shared(first, _slotsWrittenBy(256, proof));
        assertEq(sharedWithNext, 0, "index 256 writes into the first word");
        assertEq(uint256(vm.load(address(vault), word)), type(uint256).max);
        assertFalse(vault.isClaimed(257));
    }

    function test_claimTakesNoEther() public {
        vm.warp(OPEN);
        vm.deal(stranger, 1 ether);
        bytes memory data = abi.encodeCall(vault.claim, (0, leaves[0], _proof(0)));
        vm.prank(stranger);
        (bool ok,) = address(vault).call{value: 1 wei}(data);
        assertFalse(ok);
        assertFalse(vault.isClaimed(0));
        assertEq(address(vault).balance, 0);

        vm.prank(stranger);
        (ok,) = address(vault).call(data);
        assertTrue(ok, "the same call without ether must work");
        assertTrue(vault.isClaimed(0));
    }

    /// @notice Calldata that promises more proof than it carries never claims.
    function test_malformedCalldataNeverClaims() public {
        vm.warp(OPEN);
        bytes memory good = abi.encodeCall(vault.claim, (0, leaves[0], _proof(0)));

        // Cut one byte, one word, the whole proof, and all arguments.
        uint256[4] memory cuts = [uint256(1), 32, good.length - 100, good.length - 4];
        for (uint256 i; i < cuts.length; ++i) {
            bytes memory cut = new bytes(good.length - cuts[i]);
            for (uint256 j; j < cut.length; ++j) {
                cut[j] = good[j];
            }
            (bool ok,) = address(vault).call(cut);
            assertFalse(ok);
        }
        bytes4 selector = vault.claim.selector;
        (bool huge,) = address(vault).call(abi.encodeWithSelector(selector, 0, leaves[0], 0x60, type(uint256).max));
        assertFalse(huge);
        (bool far,) = address(vault).call(abi.encodeWithSelector(selector, 0, leaves[0], type(uint256).max));
        assertFalse(far);
        assertFalse(vault.isClaimed(0));
    }

    // ------------------------------------------------------------------ privileges

    /// @notice The owner can sweep and nothing else: no pause, upgrade, mint, reset or ownership change.
    function test_ownerHasNoOtherPower() public {
        vm.warp(OPEN);
        vm.prank(stranger);
        vault.claim(7, leaves[1], _proof(1));
        vm.deal(address(vault), 1 ether);
        vm.deal(OWNER, 1 ether);
        bytes32 codehash = address(vault).codehash;

        bytes[] memory calls = new bytes[](17);
        calls[0] = abi.encodeWithSignature("pause()");
        calls[1] = abi.encodeWithSignature("unpause()");
        calls[2] = abi.encodeWithSignature("transferOwnership(address)", stranger);
        calls[3] = abi.encodeWithSignature("renounceOwnership()");
        calls[4] = abi.encodeWithSignature("upgradeTo(address)", address(drop));
        calls[5] = abi.encodeWithSignature("upgradeToAndCall(address,bytes)", address(drop), "");
        calls[6] = abi.encodeWithSignature("initialize()");
        calls[7] = abi.encodeWithSignature("initialize(address)", OWNER);
        calls[8] = abi.encodeWithSignature("mint(address,uint256)", OWNER, 1);
        calls[9] = abi.encodeWithSignature("transfer(address,uint256)", stranger, 0);
        calls[10] = abi.encodeWithSignature("approve(address,uint256)", stranger, 0);
        calls[11] = abi.encodeWithSignature("setMerkleRoot(bytes32)", bytes32(0));
        calls[12] = abi.encodeWithSignature("setFee(uint256)", 1);
        calls[13] = abi.encodeWithSignature("withdraw()");
        calls[14] = abi.encodeWithSignature("sweep(address)", OWNER);
        calls[15] = abi.encodeWithSignature("resetClaim(uint256)", 7);
        calls[16] = hex"00"; // shorter than a selector

        uint256[3] memory times = [OPEN - 1, OPEN, CLOSE];
        for (uint256 t; t < times.length; ++t) {
            vm.warp(times[t]);
            for (uint256 i; i < calls.length; ++i) {
                vm.prank(OWNER);
                (bool ok,) = address(vault).call(calls[i]);
                assertFalse(ok, "an unlisted function exists");
                // Ether does not open a payable fallback either.
                vm.prank(OWNER);
                (ok,) = address(vault).call{value: 1 wei}(calls[i]);
                assertFalse(ok, "an unlisted payable function exists");
            }
        }
        assertEq(address(vault).codehash, codehash);
        assertEq(address(vault).balance, 1 ether);
        assertEq(vault.owner(), OWNER);
        (address claimant,,) = vault.claimRecord(7);
        assertEq(claimant, stranger);
    }

    /// @notice Nobody but the owner sweeps, whatever the time, the recipient or the balance.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_onlyTheOwnerSweeps(address caller, address payable to, uint256 at, uint96 held) public {
        if (caller == OWNER) caller = stranger;
        vm.warp(bound(at, 0, CLOSE * 2));
        vm.deal(address(drop), held);
        vm.prank(caller);
        (bool ok,) = address(drop).call(abi.encodeCall(drop.sweepAfterExpiry, (to)));
        assertFalse(ok);
        assertEq(address(drop).balance, held);

        vm.warp(bound(at, CLOSE, CLOSE * 2));
        vm.prank(caller);
        vm.expectRevert(TimeLockMerkleDropH20.NotOwner.selector);
        drop.sweepAfterExpiry(to);
        assertEq(address(drop).balance, held);
    }

    // ------------------------------------------------------------------ ether

    function test_deploymentTakesNoEther() public {
        bytes memory code = type(TimeLockMerkleDropH20).creationCode;
        vm.deal(address(this), 1 wei);
        address made;
        assembly ("memory-safe") {
            made := create(1, add(code, 32), mload(code))
        }
        assertEq(made, address(0), "the constructor is payable");
        assembly ("memory-safe") {
            made := create(0, add(code, 32), mload(code))
        }
        assertGt(made.code.length, 0);
    }

    /// @notice Ether that arrives before the vault exists, or without calling it, is swept like any other.
    function test_etherFromBeforeDeploymentAndForcedEtherAreSwept() public {
        bytes32 salt = keccak256("TLMD20 prefunded");
        address predicted =
            vm.computeCreate2Address(salt, keccak256(type(TimeLockMerkleDropH20).creationCode), address(this));
        vm.deal(predicted, 3 wei);
        TimeLockMerkleDropH20 funded = new TimeLockMerkleDropH20{salt: salt}();
        assertEq(address(funded), predicted);
        vm.deal(address(this), 5 wei);
        new ForcedSender{value: 5 wei}(payable(predicted));

        vm.warp(CLOSE - 1);
        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH20.NotExpired.selector);
        funded.sweepAfterExpiry(recipient);

        vm.warp(CLOSE);
        vm.prank(OWNER);
        funded.sweepAfterExpiry(recipient);
        assertEq(recipient.balance, 8 wei);
        assertEq(predicted.balance, 0);
    }

    /// @notice A recipient that is not the owner gains nothing by calling back during the sweep.
    function test_recipientCannotClaimOrSweepDuringTheSweep() public {
        bytes32[] memory proof = _proof(3);
        IntrudingRecipient intruder = new IntrudingRecipient(3, leaves[3], proof);
        vm.deal(address(vault), 2 ether);
        vm.warp(CLOSE);
        vm.prank(OWNER);
        vault.sweepAfterExpiry(payable(address(intruder)));

        assertTrue(intruder.ran());
        assertEq(intruder.claimError(), TimeLockMerkleDropH20.DropExpired.selector);
        assertTrue(intruder.sweepError() != bytes4(0), "the nested sweep succeeded");
        assertFalse(vault.isClaimed(3));
        assertEq(address(intruder).balance, 2 ether);

        // The guard is released: the owner can sweep a later deposit.
        vm.deal(address(vault), 1 wei);
        vm.prank(OWNER);
        vault.sweepAfterExpiry(recipient);
        assertEq(recipient.balance, 1 wei);
    }

    // ------------------------------------------------------------------ a wallet's gas

    /// @dev `sweepAfterExpiry` catches the result of its transfer, so a short gas limit must revert it
    /// instead of leaving a successful transaction that paid nobody.
    function test_sweepToAWalletAtAWalletsGas() public {
        vm.deal(address(drop), 1 ether);
        vm.warp(CLOSE);
        assertSameAtWalletGas(OWNER, address(drop), abi.encodeCall(drop.sweepAfterExpiry, (recipient)));
    }

    function test_sweepToAContractThatWorksOnReceiptAtAWalletsGas() public {
        LedgerRecipient ledger = new LedgerRecipient();
        vm.deal(address(drop), 1 ether);
        vm.warp(CLOSE);
        assertSameAtWalletGas(OWNER, address(drop), abi.encodeCall(drop.sweepAfterExpiry, (payable(address(ledger)))));

        // Any limit either pays in full or reverts with nothing moved.
        for (uint256 limit = 5_000; limit <= 160_000; limit += 2_500) {
            uint256 before = vm.snapshotState();
            vm.prank(OWNER);
            (bool ok,) =
                address(drop).call{gas: limit}(abi.encodeCall(drop.sweepAfterExpiry, (payable(address(ledger)))));
            assertEq(ledger.total(), ok ? 1 ether : 0);
            assertEq(address(drop).balance, ok ? 0 : 1 ether);
            if (limit == 5_000) assertFalse(ok);
            if (limit == 160_000) assertTrue(ok);
            vm.revertToStateAndDelete(before);
        }
    }

    function test_claimAtAWalletsGas() public {
        vm.warp(OPEN);
        assertSameAtWalletGas(stranger, address(vault), abi.encodeCall(vault.claim, (0, leaves[0], _proof(0))));
    }

    // ------------------------------------------------------------------ helpers

    function _randomTree(bytes32 seed, uint256 size, uint256 position)
        private
        returns (TimeLockMerkleDropH20 tree, bytes32 leaf, bytes32[] memory proof)
    {
        size = bound(size, 2, 33);
        position = bound(position, 0, size - 1);
        bytes32[] memory layer = new bytes32[](size);
        for (uint256 i; i < size; ++i) {
            layer[i] = keccak256(abi.encode(seed, i));
        }
        leaf = layer[position];
        bytes32 root;
        (root, proof) = _rootAndProof(layer, position);
        tree = _vaultWithRoot(root);
    }

    function _slotsWrittenBy(uint256 index, bytes32[] memory proof) private returns (bytes32[] memory slots) {
        vm.record();
        vault.claim(index, leaves[0], proof);
        (, slots) = vm.accesses(address(vault));
    }

    function _shared(bytes32[] memory a, bytes32[] memory b) private pure returns (uint256 count, bytes32 slot) {
        for (uint256 i; i < a.length; ++i) {
            for (uint256 j; j < b.length; ++j) {
                if (a[i] == b[j]) {
                    ++count;
                    slot = a[i];
                }
            }
        }
    }
}
