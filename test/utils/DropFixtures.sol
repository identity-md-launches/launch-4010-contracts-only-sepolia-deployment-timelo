// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {TimeLockMerkleDropH20} from "../../src/TimeLockMerkleDropH20.sol";

/// @notice Test-only helpers for exercising claims with real, nonempty Merkle proofs.
/// @dev The organizer's tree behind the production root was not supplied, so no valid nonempty proof
/// exists for it here. `_vaultWithRoot` deploys the unmodified contract and then swaps only the 32-byte
/// root constant inside its runtime code, leaving every instruction of the shipped logic in place.
abstract contract DropFixtures is Test {
    bytes32 internal constant PRODUCTION_ROOT = 0xd6eaf8d2ae46faa767fe2d207e521857f598af24b0fc3979da7c368142b8d74a;
    uint256 internal constant MEMBERS = 5;

    bytes32[] internal leaves;
    bytes32 internal fixtureRoot;

    /// @dev Five leaves give proofs of two different lengths (three siblings, and one for the promoted leaf).
    function _buildFixture() internal {
        for (uint256 i; i < MEMBERS; ++i) {
            leaves.push(_leafFor(i, _member(i)));
        }
        (fixtureRoot,) = _rootAndProof(leaves, 0);
    }

    function _member(uint256 i) internal pure returns (address) {
        return address(uint160(uint256(keccak256(abi.encode("TLMD20 fixture member", i)))));
    }

    /// @dev An example leaf format only. The contract treats leaves as opaque.
    function _leafFor(uint256 index, address account) internal pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(index, account))));
    }

    function _proof(uint256 i) internal view returns (bytes32[] memory proof) {
        (, proof) = _rootAndProof(leaves, i);
    }

    function _vaultWithRoot(bytes32 root) internal returns (TimeLockMerkleDropH20 vault) {
        vault = new TimeLockMerkleDropH20();
        bytes memory code = address(vault).code;
        uint256 replaced;
        for (uint256 i; i + 32 <= code.length; ++i) {
            bytes32 word;
            assembly ("memory-safe") {
                word := mload(add(add(code, 32), i))
            }
            if (word == PRODUCTION_ROOT) {
                assembly ("memory-safe") {
                    mstore(add(add(code, 32), i), root)
                }
                ++replaced;
                i += 31;
            }
        }
        assertGt(replaced, 0, "root constant not found in runtime");
        vm.etch(address(vault), code);
        assertEq(vault.MERKLE_ROOT(), root, "root not patched");
    }

    /// @dev Sorted-pair Keccak-256, the pairing OpenZeppelin MerkleProof.verify uses.
    function _hashPair(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        return a < b ? keccak256(abi.encode(a, b)) : keccak256(abi.encode(b, a));
    }

    /// @dev A node without a sibling is promoted unchanged to the next layer.
    function _rootAndProof(bytes32[] memory layer, uint256 position)
        internal
        pure
        returns (bytes32 root, bytes32[] memory proof)
    {
        bytes32[] memory siblings = new bytes32[](32);
        uint256 depth;
        while (layer.length > 1) {
            uint256 sibling = position ^ 1;
            if (sibling < layer.length) siblings[depth++] = layer[sibling];
            bytes32[] memory next = new bytes32[]((layer.length + 1) / 2);
            for (uint256 i; i < next.length; ++i) {
                next[i] = 2 * i + 1 < layer.length ? _hashPair(layer[2 * i], layer[2 * i + 1]) : layer[2 * i];
            }
            layer = next;
            position /= 2;
        }
        root = layer[0];
        proof = new bytes32[](depth);
        for (uint256 i; i < depth; ++i) {
            proof[i] = siblings[i];
        }
    }
}
