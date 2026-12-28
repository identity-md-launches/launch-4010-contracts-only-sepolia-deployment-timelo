# TimeLockMerkleDropH20

**Hour 20 — Fourth Inversion Identity: Four Rotations Return Home**  
Secret Santa (`#simsanta`) for cee.wtf · Hour 20 of 24 · Sepolia

The [vault](src/TimeLockMerkleDropH20.sol) records one successful submission per index. Claims cost only network gas and distribute no ETH or tokens. `symbol()` returns `TLMD20` and `totalSupply()` always returns zero. There is no minting, transfer interface, protocol token, fee, pause switch, proxy or upgrade mechanism.

## What a claim proves

**A claim needs a leaf and at least one sibling hash from the organizer's tree.** `claim` reverts `InvalidProof` when the proof is empty or when OpenZeppelin `MerkleProof.verify(proof, MERKLE_ROOT, leaf)` fails. The empty-proof rule exists because, with no siblings, the computed hash is the leaf itself, so the public `MERKLE_ROOT` would pass as its own "leaf" and anyone could take every index at unlock without any tree data. `verifyLeaf` is unchanged and still returns OpenZeppelin's exact result, including `true` for `(MERKLE_ROOT, [])`. A `true` from `verifyLeaf` with an empty proof therefore does not mean `claim` will succeed.

**The tree must have at least two leaves.** For a single-leaf tree the root is the leaf and the only proof is empty, so nothing could be claimed. The organizer must confirm this for the tree behind the fixed root before launch. It cannot be changed afterwards.

**Remaining trust assumptions.** Leaves are opaque `bytes32` values. The contract does not derive the leaf from the index or the caller and does not track used leaves, because the construction of the fixed root was not specified. As a result:

- Whoever holds one valid `(leaf, proof)` can use it for any unused index, from any address. An internal node of the tree with its shorter (nonempty) proof also verifies.
- A pending claim is visible in the mempool and can be copied and submitted first.
- The first record per index is final. There is no reset and no admin over claims, so a taken index reverts `AlreadyClaimed` for everyone else for the rest of the window.

Publishing a proof therefore shares the ability to claim. Treat a record as a timestamped submission by someone who held tree data. Do not use it alone to authenticate an intended recipient, authorize a payout or prove individual eligibility. Binding a claim to its recipient needs a leaf computed on chain from `(index, msg.sender)`, which only works if the root was built that way. That is a decision for the requester and would be a different contract.

## Deployment parameters

| Parameter | Fixed value |
| --- | --- |
| Network | Sepolia, chain ID `11155111` |
| Application | `TimeLockMerkleDropH20` only |
| Constructor arguments / value | `[]` / 0 wei |
| `owner()` | `0x293a101C65A367263141E0F354f1c6fCD190CEf3` |
| `DROP_HOUR` | `20` |
| `UNLOCK_AT` inclusive | `1798722000` · 2026-12-31 13:00:00 UTC |
| `EXPIRES_AT` exclusive | `1798808400` · 2027-01-01 13:00:00 UTC |
| `MERKLE_ROOT` | `0xd6eaf8d2ae46faa767fe2d207e521857f598af24b0fc3979da7c368142b8d74a` |

The factory can deploy at any timestamp. The 86,400-second window is absolute. A late launch shortens the usable window and deployment at or after expiry leaves claims permanently closed. The chain is a deployment target, with no constructor dependency on chain state or external contracts. The supplied launch owner is compiled in to keep deployment argument-free and independent of the factory and transaction origin.

## After launch

- **Launch operator** — Confirm chain ID, verified runtime, owner, dates and root at the confirmed address before publishing it. There are no initialization calls or settings. The launch service handles the manifest, broadcast and explorer verification.
- **Organizer** — Confirm the tree has at least two leaves, so every leaf has a nonempty proof. Distribute each index, leaf and sibling list to its intended holder privately if only that holder should be able to claim. Check the actual data with `verifyLeaf(leaf, proof)`, which uses sorted Keccak-256 pairs and works at any time. The contract stores only the fixed root and submitted records.
- **Claimant** — Check `isWindowOpen()` and `isClaimed(index)`, then call `claim(index, leaf, proof)` with zero ETH and a nonempty proof. Keep the leaf and proof private until the claim is mined. The inclusion block timestamp determines acceptance. The checks run in order and revert with `NotYetUnlocked`, `DropExpired`, `AlreadyClaimed` or `InvalidProof`.
- **Indexer** — Watch `DropClaimed` with indexed hour, index and caller. The event data contains the leaf and a `uint64` timestamp. `claimRecord(index)` returns the claimant, leaf and timestamp in that order, all zero for an unused index. The bitmap packs 256 indices per word. Records remain readable after expiry and sweeping.
- **Owner** — Optional native ETH sent directly to the vault stays there until expiry. Starting at `EXPIRES_AT`, only the fixed owner can call `sweepAfterExpiry(to)` to send the full balance to a chosen payable recipient. Zero and vault addresses are rejected. An empty balance skips the transfer. A successful transfer emits `Swept`. A failed transfer reverts the entire sweep, allowing a retry. Later deposits can be swept again. OpenZeppelin `ReentrancyGuard` blocks nested sweeps. Ownership cannot be rotated or recovered. Losing control of the owner strands ETH. Do not send tokens, which have no recovery path.

## Build and test

Use Foundry with solc **0.8.24** installed. The root profile targets Shanghai, enables the optimizer with 200 runs and sets `bytecode_hash = "none"`. No RPC, wallet, submodule or package installation is needed for testing. The repository includes the required sources and licenses from OpenZeppelin Contracts 5.4.0 and forge-std 1.9.7 under `lib/`. The vault has no external library links.

```sh
forge build
FOUNDRY_FUZZ_SEED=0x2a25884a17d564f996404ba036fea2dc49adca3e8510221723f6bce7def4f5fe forge test
forge fmt --check
```

The [tests](test/TimeLockMerkleDropH20.t.sol) use local time warps, CREATE2 deployments, event assertions, bitmap boundary cases, failed transfers and a contract owner that attempts a nested sweep. The organizer's tree was not supplied, so no valid nonempty proof exists here for the production root. Successful claims are therefore tested against a five-leaf fixture tree: [`test/utils/DropFixtures.sol`](test/utils/DropFixtures.sol) deploys the unmodified contract and swaps only the 32-byte root constant in its runtime code, so the shipped logic runs with real proofs of two different lengths. Those tests cover the revert at `UNLOCK_AT - 1`, claims at `UNLOCK_AT` and `EXPIRES_AT - 1`, duplicates, the revert at `EXPIRES_AT`, wrong leaves, altered, shortened and extended proofs, and leaf reuse across indices. Against the production root they show that the public root with an empty proof, any empty proof and arbitrary fuzzed proofs are all rejected and record nothing. The single-leaf limit above has its own test. Passing tests are not a security audit. The launch operator should obtain independent review before entrusting funds to the vault.
