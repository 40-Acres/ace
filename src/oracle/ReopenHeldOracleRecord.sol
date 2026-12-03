// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import {ChainlinkDataFeed} from "./ChainlinkDataFeed.sol";
import {HeldOracleRecord} from "./HeldOracleRecord.sol";
import {SequencerUptime} from "./SequencerUptime.sol";

/// @title ReopenHeldOracleRecord
/// @notice `HeldOracleRecord` for a feed that closes: dark for HOLD after any round that ends a silence longer than HOLD_GAP.
/// @notice Through a silence the read stays lit up to MAX_STALENESS, its latest round having stood HOLD; a print ending one over HOLD_GAP is held.
/// @notice While the latest round is under HOLD old, the read is lit only if the round standing HOLD ago is at most HOLD_GAP old.
/// @notice The hold darkens every price read and `creditOpen`: no crank, borrow, extension or withdrawal, and no band-on take, for HOLD after a reopen.
/// @notice A silence just under HOLD_GAP may darken part of the HOLD after it, the safe direction; a halt shorter than that is not held.
/// @notice The settle twin is `HeldOracleRecord`'s, ungated; every recorded take reads `minPrice`, so no market settles on this record in a hold.
/// @notice A search reads at most MAX_PROBES past rounds to answer; a history it cannot answer in that many reads dark.
/// @notice A feed phase's first round reads dark until it is HOLD old, as does any unfit or out-of-order round the search reads.
/// @dev A feed that also keeps market hours takes `WeekendDarkOracleRecord`, this record dark through the weekend besides.
contract ReopenHeldOracleRecord is HeldOracleRecord {
    uint256 public constant REOPEN_HOLD = HOLD; // the dark window after a silence over HOLD_GAP; a plain `HeldOracleRecord` has no such getter
    uint256 public constant MAX_PROBES = 16; // the most past rounds a read searches: a live window to 2^15 rounds, a reopen bisected to 256 back

    uint256 public immutable HOLD_GAP; // a print ending a silence longer than this is held for REOPEN_HOLD

    /// @dev `HeldOracleRecord`'s rails, and HOLD < holdGap <= maxStaleness, so a hold ends before its round turns stale.
    constructor(address feed, address quote, address collateral, uint256 maxStaleness, address sequencerFeed, uint256 grace, uint256 holdGap)
        HeldOracleRecord(feed, quote, collateral, maxStaleness, sequencerFeed, grace)
    {
        if (holdGap <= HOLD || holdGap > maxStaleness) revert BadParams();
        HOLD_GAP = holdGap;
    }

    /// @notice Whether new credit may open: `HeldOracleRecord`'s test, and outside a reopen hold, so it still implies a lit price.
    function creditOpen() external view override returns (bool) {
        return _creditOpen();
    }

    /// @dev `creditOpen`'s body, for a subclass to gate ahead of it.
    function _creditOpen() internal view virtual returns (bool) {
        (bool up, uint256 startedAt) = SequencerUptime.status(SEQUENCER_FEED);
        (uint80 id, uint256 a, uint256 upd) = ChainlinkDataFeed.latestRound(FEED, MAX_STALENESS);
        return _frame(a) != 0 && _live(up, startedAt, upd) && _heldThroughGap(id, upd);
    }

    /// @dev `HeldOracleRecord`'s price, zero inside a reopen hold; the latest round is read once for both.
    function _lit() internal view virtual override returns (uint256 p) {
        (bool up, uint256 startedAt) = SequencerUptime.status(SEQUENCER_FEED);
        if (!SequencerUptime.pastGrace(up, startedAt, GRACE)) return 0;
        (uint80 id, uint256 a, uint256 upd) = ChainlinkDataFeed.latestRound(FEED, MAX_STALENESS);
        p = _frame(a);
        if (p != 0 && !_heldThroughGap(id, upd)) p = 0;
    }

    /// @dev Lit when the latest round has stood HOLD, however old: staleness is the latest round's own check, against MAX_STALENESS.
    /// @dev Otherwise, whether the round standing HOLD ago, the last stamped at or before it, is at most HOLD_GAP old; `id` is the fit latest, stamped `upd`.
    function _heldThroughGap(uint80 id, uint256 upd) internal view returns (bool) {
        if (block.timestamp < HOLD_GAP) return false;
        uint256 from = block.timestamp - HOLD;
        if (upd <= from) return true; // the latest round has stood the whole hold and is fit now
        return _fitInBand(id, upd, from, block.timestamp - HOLD_GAP);
    }

    /// @dev Whether a round back from `id`, stamped `upd` after `from`, inside `id`'s phase, is stamped in [fresh, from]; false on any doubt.
    /// @dev For rounds in stamp order that is the rule: the round standing at `from` is in the band exactly when some round at or before it is.
    /// @dev Gallops back from `id` by 1, 2, 4, ...; the first probe at or before `from` answers, unless it is older than `fresh`, past a gap.
    /// @dev Then it bisects that bracket, as Uniswap v3's `Oracle.binarySearch` does a ring, stopping at the first probe in the band.
    /// @dev The bracket keeps `lo` at or before `from` and older than `fresh`, `hi` after `from`, so each step reads one round, never v3's pair.
    /// @dev HAND-ROLLED: v3's search runs on its own observation ring; galloping brackets a history with no known oldest end.
    function _fitInBand(uint80 id, uint256 upd, uint256 from, uint256 fresh) internal view returns (bool) {
        uint80 first = (id >> 64 << 64) + 1; // a proxy's id carries its phase above 64 bits: no round below this one is in the phase
        if (id <= first) return false;
        (uint80 lo, uint80 hi, uint256 loAt, uint256 hiAt) = (0, id, 0, upd);
        uint256 probes;
        for (uint80 step = 1;; step <<= 1) {
            uint80 p = id - first > step ? id - step : first;
            if (++probes > MAX_PROBES) return false;
            (uint256 a, uint256 u) = ChainlinkDataFeed.pastRound(FEED, p);
            if (a == 0 || u > hiAt) return false; // unfit, or stamped after a later round
            if (u <= from) {
                if (u >= fresh) return true;
                (lo, loAt) = (p, u);
                break;
            }
            if (p == first) return false; // the phase's first round is still inside the hold
            (hi, hiAt) = (p, u);
        }
        while (hi - lo > 1) {
            uint80 mid = lo + (hi - lo) / 2;
            if (++probes > MAX_PROBES) return false;
            (uint256 a, uint256 u) = ChainlinkDataFeed.pastRound(FEED, mid);
            if (a == 0 || u < loAt || u > hiAt) return false;
            if (u > from) (hi, hiAt) = (mid, u);
            else if (u >= fresh) return true;
            else (lo, loAt) = (mid, u);
        }
        return false; // the round standing at `from` is `lo`, and it is older than `fresh`
    }
}
