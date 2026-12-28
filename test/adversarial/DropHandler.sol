// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {TimeLockMerkleDropH20} from "../../src/TimeLockMerkleDropH20.sol";
import {DropFixtures} from "../utils/DropFixtures.sol";

/// @dev Has no receive function, so any transfer to it fails.
contract RejectingRecipient {}

/// @dev Keeps half of what it is sent and pays the rest back to the vault inside the same sweep.
contract BouncingRecipient {
    uint256 public bounced;

    receive() external payable {
        uint256 back = msg.value / 2;
        bounced += back;
        (bool ok,) = msg.sender.call{value: back}("");
        require(ok, "vault refused the returned ether");
    }
}

/// @dev Forces ether into `target` without running its code.
contract ForcedSender {
    constructor(address payable target) payable {
        selfdestruct(target);
    }
}

/// @notice Drives the vault with random claims, deposits, sweeps and time steps, and keeps its own model.
/// @dev The model comes from the brief, not from the contract. A call that ends differently from the model
/// is recorded in `violations` instead of reverting, because a reverting handler call is discarded and
/// would hide the difference from the invariants.
contract DropHandler is DropFixtures {
    uint256 internal constant OPEN = 1_798_722_000;
    uint256 internal constant CLOSE = 1_798_808_400;
    address internal constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    struct Expected {
        address claimant;
        bytes32 leaf;
        uint256 at;
    }

    TimeLockMerkleDropH20 public immutable vault;
    address payable public immutable wallet = payable(address(uint160(uint256(keccak256("TLMD20 sweep wallet")))));
    RejectingRecipient public immutable rejecter = new RejectingRecipient();
    BouncingRecipient public immutable bouncer = new BouncingRecipient();

    uint256[] public indices;
    mapping(uint256 index => Expected) public expected;

    uint256 public clock;
    uint256 public etherIn;
    uint256 public etherOut;

    uint256 public violations;
    string public lastViolation;

    // How often each outcome was reached, so a test can show that the model is exercised.
    uint256 public accepted;
    mapping(bytes4 reason => uint256) public refusals;
    uint256 public paidSweeps;

    constructor() {
        _buildFixture();
        vault = _vaultWithRoot(fixtureRoot);
        clock = OPEN - 1 hours;
        vm.warp(clock);

        // Few enough to collide often, on both sides of two bitmap word boundaries and at both ends.
        indices = [0, 1, 20, 254, 255, 256, 257, 511, 512];
        indices.push(1 << 255);
        indices.push(type(uint256).max - 1);
        indices.push(type(uint256).max);
    }

    function indexCount() external view returns (uint256) {
        return indices.length;
    }

    // ------------------------------------------------------------------ actions

    /// @dev Mostly small steps, sometimes exactly onto or one second before the next boundary.
    function passTime(uint256 seed, uint256 step) external {
        uint256 mode = seed % 8;
        uint256 boundary = clock < OPEN ? OPEN : CLOSE;
        if (mode == 0 && clock < boundary - 1) clock = boundary - 1;
        else if (mode <= 2 && clock < boundary) clock = boundary;
        else if (mode <= 4) clock += bound(step, 1, 3 hours);
        else clock += 1;
        vm.warp(clock);
    }

    function claim(uint256 callerSeed, uint256 indexSeed, uint256 memberSeed, uint256 defect) external {
        vm.warp(clock);
        uint256 index = indices[indexSeed % indices.length];
        uint256 member = memberSeed % MEMBERS;
        bytes32 leaf = leaves[member];
        bytes32[] memory proof = _proof(member);
        bool valid = true;

        // Three calls in eight carry a broken leaf or proof.
        if (defect % 8 == 0) {
            leaf ^= bytes32(uint256(1) << ((defect >> 8) % 256));
            valid = false;
        } else if (defect % 8 == 1) {
            proof[(defect >> 16) % proof.length] ^= bytes32(uint256(1) << ((defect >> 8) % 256));
            valid = false;
        } else if (defect % 8 == 2) {
            proof = new bytes32[](0);
            valid = false;
        }

        bytes4 reason;
        if (clock < OPEN) reason = TimeLockMerkleDropH20.NotYetUnlocked.selector;
        else if (clock >= CLOSE) reason = TimeLockMerkleDropH20.DropExpired.selector;
        else if (expected[index].claimant != address(0)) reason = TimeLockMerkleDropH20.AlreadyClaimed.selector;
        else if (!valid) reason = TimeLockMerkleDropH20.InvalidProof.selector;

        address caller = _actor(callerSeed);
        vm.prank(caller);
        (bool ok, bytes memory returned) =
            address(vault).call(abi.encodeCall(TimeLockMerkleDropH20.claim, (index, leaf, proof)));

        if (reason == bytes4(0)) {
            if (!ok) return _violation("a valid claim reverted");
            expected[index] = Expected(caller, leaf, clock);
            ++accepted;
        } else {
            if (ok) return _violation("a claim that must revert succeeded");
            if (bytes4(returned) != reason) return _violation("a claim reverted for the wrong reason");
            ++refusals[reason];
        }
    }

    function deposit(uint256 amount, bool forced) external {
        vm.warp(clock);
        amount = bound(amount, 0, 10 ether);
        vm.deal(address(this), amount);
        if (forced) {
            new ForcedSender{value: amount}(payable(address(vault)));
        } else {
            (bool ok,) = address(vault).call{value: amount}("");
            if (!ok) return _violation("a plain deposit was refused");
        }
        etherIn += amount;
    }

    function sweep(uint256 callerSeed, uint256 recipientSeed) external {
        vm.warp(clock);
        // Half of the calls come from the owner.
        address caller = callerSeed % 2 == 0 ? OWNER : _actor(callerSeed >> 1);
        address payable to = _recipient(recipientSeed);
        uint256 held = address(vault).balance;
        uint256 had = to.balance;
        uint256 bouncedBefore = bouncer.bounced();

        vm.prank(caller);
        (bool ok, bytes memory returned) =
            address(vault).call(abi.encodeCall(TimeLockMerkleDropH20.sweepAfterExpiry, (to)));

        bool notOwner = caller != OWNER;
        bool early = clock < CLOSE;
        bool badRecipient = to == address(0) || to == address(vault);
        bool refused = to == address(rejecter) && held > 0;

        if (notOwner || early || badRecipient || refused) {
            if (ok) return _violation("a sweep that must revert succeeded");
            // The brief fixes no order between these checks, so any reason that applies is right.
            bytes4 reason = bytes4(returned);
            bool named = (notOwner && reason == TimeLockMerkleDropH20.NotOwner.selector)
                || (early && reason == TimeLockMerkleDropH20.NotExpired.selector)
                || (badRecipient && reason == TimeLockMerkleDropH20.InvalidRecipient.selector)
                || (refused && reason == TimeLockMerkleDropH20.SweepFailed.selector);
            if (!named) return _violation("a sweep reverted for the wrong reason");
            if (address(vault).balance != held) return _violation("a reverted sweep moved ether");
            ++refusals[reason];
            return;
        }

        if (!ok) return _violation("the owner's sweep after expiry reverted");
        uint256 back = bouncer.bounced() - bouncedBefore;
        if (to.balance != had + held - back) return _violation("the recipient did not get the whole balance");
        etherOut += held;
        etherIn += back;
        if (held > 0) ++paidSweeps;
    }

    // ------------------------------------------------------------------ choices

    function _actor(uint256 seed) private view returns (address) {
        uint256 i = seed % (MEMBERS + 2);
        if (i < MEMBERS) return _member(i);
        return i == MEMBERS ? OWNER : address(this);
    }

    /// @dev Three seeds in eight name a wallet and two a contract that takes the ether and returns half.
    function _recipient(uint256 seed) private view returns (address payable) {
        uint256 i = seed % 8;
        if (i == 0) return payable(address(0));
        if (i == 1) return payable(address(vault));
        if (i == 2) return payable(address(rejecter));
        if (i <= 4) return payable(address(bouncer));
        return wallet;
    }

    function _violation(string memory what) private {
        ++violations;
        lastViolation = what;
    }
}
