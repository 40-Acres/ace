// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import {IAceLenderOps} from "../../interfaces/IAceLenderOps.sol";
import {AceVaultFlows} from "./AceVaultFlows.sol";
import {AceVaultInKind} from "./AceVaultInKind.sol";
import {AceVaultNav} from "./AceVaultNav.sol";

/// @notice An AceVault's raw-read view, the one way into its storage from outside.
interface IVaultSlots {
    function extsload(bytes32[] calldata slots) external view returns (bytes32[] memory words);
}

/// @title AceVaultTrackerReads
/// @notice An AceVault's share tracker read from outside, by the vault's `extsload`: the recoveries word, the latest batch, a balance at a block, a supply.
/// @notice It also reads the entry gate's unsold leg, the tracker's fold gate beside two of the vault's own words.
/// @notice The offsets are kept here once for every outside reader: `AceVaultLens`, a recoveries door and its router alike.
/// @dev Internal: it compiles into its caller; each offset must match `AceVaultInKind.Layout`, or `VaultLayout` for the vault's own.
library AceVaultTrackerReads {
    bytes32 internal constant ROOT = AceVaultInKind.ROOT; // the tracker's namespace
    uint256 internal constant RECOVERIES = 0; // nonzero in recoveries mode
    uint256 internal constant TOKENS = 4; // every token a payout carried
    uint256 internal constant TRACKED_SUPPLY = 5;
    uint256 internal constant CLOCK = 6; // uint48 batchCount, uint48 foldBlock
    uint256 internal constant BATCHES = 7; // batch => (block | supply << 48)
    uint256 internal constant HOLDERS = 8; // holder => its tracked balance's checkpoints (block | balance << 48), their count at the base slot
    uint256 internal constant CURSOR = 9; // holder => token => next payout, then at bit 128 the checkpoint index its walk reads
    uint256 internal constant PAYOUTS = 10; // token => [(batch | units << 48)]

    bytes32 internal constant STORE = AceVaultFlows.ROOT; // the vault's own namespace
    uint256 internal constant EXEMPT_SETTLED = 5; // in it: the hub's settled count the guardian's exemption covers
    uint256 internal constant OPEN_SEIZED = 10; // in it: the door's keys still open, each shutting entry

    /// @notice A holder's checkpoint trace: where its entries start, how many there are, and the latest, read once to search for many blocks.
    struct Trace {
        bytes32 start;
        uint256 count;
        uint256 last;
    }

    /// @notice Whether `vault` runs in recoveries mode.
    function recoveriesOf(address vault) internal view returns (bool) {
        return _word(vault, _at(RECOVERIES)) != 0;
    }

    /// @notice The latest batch on `vault`: its index, and the block it was opened at or last re-stamped to; both zero for none.
    function batchOf(address vault) internal view returns (uint256 batch, uint256 atBlock) {
        batch = uint48(_word(vault, _at(CLOCK)));
        if (batch != 0) atBlock = uint48(_word(vault, _slot(batch, BATCHES)));
    }

    /// @notice Batch `batch`'s block as stored, and the tracked supply that block ended with, whether the batch has folded or not.
    /// @notice The supply reads zero while the batch cannot close: in its own block, or waiting over no tracked share, which re-stamps its block.
    function supplyAt(address vault, uint256 batch) internal view returns (uint256 atBlock, uint256 supply) {
        bytes32[] memory slots = new bytes32[](3);
        (slots[0], slots[1], slots[2]) = (_slot(batch, BATCHES), _at(CLOCK), _at(TRACKED_SUPPLY));
        bytes32[] memory words = IVaultSlots(vault).extsload(slots);
        uint256 batchWord = uint256(words[0]);
        (atBlock, supply) = (uint48(batchWord), batchWord >> 48);
        uint256 clock = uint256(words[1]);
        if (supply == 0 && batch == uint48(clock)) supply = waiting(clock, uint256(words[2]));
    }

    /// @notice The latest batch's index on `vault` and its tracked supply now, in one read; the index is zero for none.
    function latest(address vault) internal view returns (uint256 batch, uint256 trackedSupply) {
        bytes32[] memory slots = new bytes32[](2);
        (slots[0], slots[1]) = (_at(CLOCK), _at(TRACKED_SUPPLY));
        bytes32[] memory words = IVaultSlots(vault).extsload(slots);
        (batch, trackedSupply) = (uint48(uint256(words[0])), uint256(words[1]));
    }

    /// @notice `holder`'s tracked balance on `vault` as block `blockNumber` ended: its last checkpoint at or before that block, zero before its first.
    function balanceAt(address vault, address holder, uint256 blockNumber) internal view returns (uint256) {
        return balanceIn(vault, traceOf(vault, holder), blockNumber);
    }

    /// @notice `holder`'s checkpoint trace on `vault`: its count, and its latest entry when it has one.
    function traceOf(address vault, address holder) internal view returns (Trace memory t) {
        bytes32 base = _slot(uint160(holder), HOLDERS);
        t.count = _word(vault, base);
        if (t.count == 0) return t;
        t.start = keccak256(abi.encode(base));
        t.last = _word(vault, _plus(t.start, t.count - 1));
    }

    /// @notice The balance trace `t` held as block `blockNumber` ended: zero before its first entry.
    /// @dev The latest entry first, as a holder unmoved since is the common case, then a binary search below it, one word a probe.
    /// @dev HAND-ROLLED: OZ `Checkpoints` looks up only its caller's own storage, and this trace is the vault's, read by `extsload`.
    function balanceIn(address vault, Trace memory t, uint256 blockNumber) internal view returns (uint256 held) {
        if (t.count == 0) return 0;
        if (uint48(t.last) <= blockNumber) return t.last >> 48;
        (uint256 lo, uint256 hi) = (0, t.count - 1);
        while (lo < hi) {
            uint256 mid = (lo + hi) / 2;
            uint256 entry = _word(vault, _plus(t.start, mid));
            if (uint48(entry) > blockNumber) hi = mid;
            else (lo, held) = (mid + 1, entry >> 48);
        }
    }

    /// @notice The supply a batch left open by an earlier block closes on now, from the tracker's clock word and tracked supply; zero if it cannot.
    function waiting(uint256 clock, uint256 trackedSupply) internal view returns (uint256) {
        uint256 foldBlock = uint48(clock >> 48);
        return foldBlock != 0 && foldBlock < block.number ? trackedSupply : 0;
    }

    /// @notice Whether a batch opened at this block over tracked shares shuts entry, from the same two words: the vault's fold gate.
    function openHere(uint256 clock, uint256 trackedSupply) internal view returns (bool) {
        return uint48(clock >> 48) == block.number && trackedSupply != 0;
    }

    /// @notice Whether `vault`'s entry waits on a pot now: a tracked batch opened this block, or a pot or open key no exemption covers.
    /// @notice An exit then pays the standing loss and takes no share of its recovery; `ace` and `asset` are the vault's hub and asset.
    /// @dev An untracked vault never writes the tracker's words, so its fold-gate leg reads false here, as the vault's own `TRACKED` test skips it.
    function unsoldOf(address vault, address ace, address asset) internal view returns (bool) {
        bytes32[] memory slots = new bytes32[](4);
        (slots[0], slots[1]) = (_at(CLOCK), _at(TRACKED_SUPPLY));
        (slots[2], slots[3]) = (bytes32(uint256(STORE) + OPEN_SEIZED), bytes32(uint256(STORE) + EXEMPT_SETTLED));
        bytes32[] memory words = IVaultSlots(vault).extsload(slots);
        if (openHere(uint256(words[0]), uint256(words[1]))) return true;
        (uint256 unsoldPots, uint256 settledPots) = IAceLenderOps(ace).lenderUnresolved(vault, asset);
        return AceVaultNav.unsold(unsoldPots, uint256(words[2]), settledPots, uint256(words[3]));
    }

    /// @dev One raw word of `vault`.
    function _word(address vault, bytes32 slot) private view returns (uint256) {
        bytes32[] memory slots = new bytes32[](1);
        slots[0] = slot;
        return uint256(IVaultSlots(vault).extsload(slots)[0]);
    }

    /// @dev The tracker member at `offset` from its root.
    function _at(uint256 offset) private pure returns (bytes32) {
        return bytes32(uint256(ROOT) + offset);
    }

    /// @dev The word `key` maps to in the tracker's mapping at `offset`; an address key is passed as its 160-bit number, which encodes alike.
    function _slot(uint256 key, uint256 offset) private pure returns (bytes32) {
        return keccak256(abi.encode(key, _at(offset)));
    }

    /// @dev The word `i` slots past `slot`.
    function _plus(bytes32 slot, uint256 i) private pure returns (bytes32) {
        return bytes32(uint256(slot) + i);
    }
}
