// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {BitMaps} from "@openzeppelin/contracts/utils/structs/BitMaps.sol";

/// @title Secret Santa Hour 20 — Fourth Inversion Identity: Four Rotations Return Home
/// @notice Records the first successful submission per index. Claims transfer no assets.
contract TimeLockMerkleDropH20 is ReentrancyGuard {
    using BitMaps for BitMaps.BitMap;

    uint8 public constant DROP_HOUR = 20;
    uint256 public constant UNLOCK_AT = 1_798_722_000;
    uint256 public constant EXPIRES_AT = 1_798_808_400;
    bytes32 public constant MERKLE_ROOT = 0xd6eaf8d2ae46faa767fe2d207e521857f598af24b0fc3979da7c368142b8d74a;

    // The factory creates the vault. Only the launch owner can sweep.
    address private constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    struct Claim {
        address claimant;
        uint64 claimedAt;
        bytes32 leaf;
    }

    BitMaps.BitMap private _claimed;
    mapping(uint256 index => Claim) private _records;

    error NotYetUnlocked();
    error DropExpired();
    error AlreadyClaimed();
    error InvalidProof();
    error NotOwner();
    error NotExpired();
    error InvalidRecipient();
    error SweepFailed();

    event DropClaimed(
        uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt
    );
    event Swept(address indexed to, uint256 amount);

    receive() external payable {}

    function owner() external pure returns (address) {
        return OWNER;
    }

    function symbol() external pure returns (string memory) {
        return "TLMD20";
    }

    function totalSupply() external pure returns (uint256) {
        return 0;
    }

    function isWindowOpen() external view returns (bool) {
        return block.timestamp >= UNLOCK_AT && block.timestamp < EXPIRES_AT;
    }

    function isClaimed(uint256 index) public view returns (bool) {
        return _claimed.get(index);
    }

    function claimRecord(uint256 index) external view returns (address claimant, bytes32 leaf, uint64 claimedAt) {
        Claim storage record = _records[index];
        return (record.claimant, record.leaf, record.claimedAt);
    }

    /// @dev The supplied leaf is opaque. It is not bound to the caller or index.
    /// With an empty proof, OpenZeppelin accepts exactly MERKLE_ROOT as the leaf, so this
    /// view returns true for the public root. claim() does not accept that case.
    function verifyLeaf(bytes32 leaf, bytes32[] calldata proof) public pure returns (bool) {
        return MerkleProof.verify(proof, MERKLE_ROOT, leaf);
    }

    /// @dev An empty proof is rejected: it only verifies the public MERKLE_ROOT itself, which
    /// proves no knowledge of the tree. A claim needs at least one sibling hash.
    function claim(uint256 index, bytes32 leaf, bytes32[] calldata proof) external {
        if (block.timestamp < UNLOCK_AT) revert NotYetUnlocked();
        if (block.timestamp >= EXPIRES_AT) revert DropExpired();
        if (isClaimed(index)) revert AlreadyClaimed();
        if (proof.length == 0 || !verifyLeaf(leaf, proof)) revert InvalidProof();

        // The expiry check bounds the timestamp well below the uint64 limit.
        uint64 claimedAt = uint64(block.timestamp);
        _claimed.set(index);
        _records[index] = Claim({claimant: msg.sender, claimedAt: claimedAt, leaf: leaf});
        emit DropClaimed(DROP_HOUR, index, msg.sender, leaf, claimedAt);
    }

    /// @notice Send the full native balance, including any ETH received since an earlier sweep.
    function sweepAfterExpiry(address payable to) external nonReentrant {
        if (msg.sender != OWNER) revert NotOwner();
        if (block.timestamp < EXPIRES_AT) revert NotExpired();
        if (to == address(0) || to == address(this)) revert InvalidRecipient();

        uint256 amount = address(this).balance;
        if (amount == 0) return;

        emit Swept(to, amount);
        (bool success,) = to.call{value: amount}("");
        if (!success) revert SweepFailed();
    }
}
