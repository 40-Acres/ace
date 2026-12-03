// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {IAggregatorV3} from "../interfaces/IAggregatorV3.sol";
import {IERC20Decimals} from "../interfaces/IERC20Decimals.sol";
import {IPersistenceRecord} from "../interfaces/IPersistenceRecord.sol";
import {ChainlinkDataFeed} from "./ChainlinkDataFeed.sol";
import {SequencerUptime} from "./SequencerUptime.sol";

/// @title HeldOracleRecord
/// @notice ORACLE-class record for one ordered pair on an L2: a Chainlink feed, gated by the sequencer's uptime, quote atoms per collateral atom at 2^96.
/// @notice THE PRICE IS THE LATEST FIT ROUND: `minPrice` holds a zero-length window, so a borrow, a crank and every recorded take all price off that one round.
/// @notice THE SETTLE TWIN HOLDS: under `x` on every round of the last HOLD and the one standing at its start, each printed past the grace.
/// @notice Every other read is dark (0/false) only while the sequencer is down, inside its post-restart grace, or the round is stale.
/// @dev No owner and no setter: the feed, the pair, the staleness and the grace are fixed at construction, inside the rails.
/// @dev `_window`, `_walk` and `_live` are copies of `NftAccountRecord`'s, its `maxStaleness` and `grace` read as `MAX_STALENESS` and `GRACE`.
/// @dev Copied, not shared through a library, so the deployed `NftAccountRecord` keeps its code; a fix to one is owed to the other.
/// @dev Every leg is a try: a reverting leg, an unfit round or an absurd word answers CLOSED; a return too short to decode reverts the read.
contract HeldOracleRecord is IPersistenceRecord {
    error BadParams(); // a zero address, a pair of one token, or a staleness or grace outside its rail
    error WrongPair(); // a read on a pair this record does not price

    uint256 public constant HOLD = 30 minutes; // the settle twin's window: every round in it, and the one standing at its start, must sit under
    uint256 public constant MAX_HOLD_ROUNDS = 64; // the most past rounds the hold reads; a window holding more answers not yet
    uint256 public constant STALENESS_RAIL = 2 days; // the most the staleness may be
    uint256 public constant GRACE_RAIL = 1 days; // the most the grace may be

    IAggregatorV3 public immutable FEED; // the collateral's USD feed
    address public immutable QUOTE; // the quote, read at one dollar
    address public immutable COLLATERAL;
    address public immutable SEQUENCER_FEED; // the L2 sequencer uptime feed
    uint256 public immutable MAX_STALENESS; // seconds since the round's update before every read answers closed
    uint256 public immutable GRACE; // seconds after a restart before any read answers
    uint256 internal immutable PRICE_NUM; // the hub's frame times the quote's atoms per whole token
    uint256 internal immutable PRICE_DEN; // the feed's scale times the collateral's atoms per whole token

    /// @dev The pair's and the feed's decimals are read here, once; nothing in the price path reads them again.
    /// @param feed The collateral's USD feed.
    /// @param quote The quote, priced at one dollar.
    /// @param collateral The collateral the feed prices.
    /// @param maxStaleness The longest a round stays usable, in (0, 2 days].
    /// @param sequencerFeed The sequencer uptime feed.
    /// @param grace The post-restart wait, in (0, 1 day].
    constructor(address feed, address quote, address collateral, uint256 maxStaleness, address sequencerFeed, uint256 grace) {
        if (feed == address(0) || quote == address(0) || collateral == address(0) || sequencerFeed == address(0) || quote == collateral) revert BadParams();
        if (maxStaleness == 0 || maxStaleness > STALENESS_RAIL || grace == 0 || grace > GRACE_RAIL) revert BadParams();
        FEED = IAggregatorV3(feed);
        QUOTE = quote;
        COLLATERAL = collateral;
        SEQUENCER_FEED = sequencerFeed;
        MAX_STALENESS = maxStaleness;
        GRACE = grace;
        PRICE_NUM = (1 << 96) * 10 ** IERC20Decimals(quote).decimals();
        PRICE_DEN = 10 ** IAggregatorV3(feed).decimals() * 10 ** IERC20Decimals(collateral).decimals();
    }

    /* ============================== THE PAIR ============================== */

    /// @notice The one ordered pair this record prices; genesis refuses any other.
    function supportsPair(address quote, address collateral) external view returns (bool) {
        return quote == QUOTE && collateral == COLLATERAL;
    }

    /// @dev A wrong-pair read is a wiring bug, unreachable from a created market: revert loudly.
    function _requirePair(address quote, address collateral) internal view {
        if (quote != QUOTE || collateral != COLLATERAL) revert WrongPair();
    }

    /* ============================== THE READS ============================== */

    /// @notice Below `x` on the latest fit round, past the grace; false under any doubt.
    function persistedBelowDistress(address quote, address collateral, uint256 x) external view returns (bool) {
        _requirePair(quote, collateral);
        uint256 p = _lit();
        return p != 0 && p < x;
    }

    /// @notice Below `x` on every round of the last HOLD and the one standing at its start, each printed past the grace; false under any doubt.
    function persistedBelowSettle(address quote, address collateral, uint256 x) external view returns (bool) {
        _requirePair(quote, collateral);
        return _heldBelow(x);
    }

    /// @notice Above `x` on the latest fit round, past the grace; false under any doubt.
    /// @dev Not an interface member: no hub verb asks the recovery question, only a view does.
    function persistedAbove(address quote, address collateral, uint256 x) external view returns (bool) {
        _requirePair(quote, collateral);
        return _lit() > x;
    }

    /// @notice The latest fit round's price, past the grace; 0 when dark.
    function lastObserved(address quote, address collateral) external view returns (uint256) {
        _requirePair(quote, collateral);
        return _lit();
    }

    /// @notice The windowed minimum IS the latest fit round's price, past the grace: the window is zero-length, and 0 is dark.
    function minPrice(address quote, address collateral) external view returns (uint256) {
        _requirePair(quote, collateral);
        return _lit();
    }

    /// @notice Whether new credit may open: the sequencer is past its grace and the feed is live, with a round printed after the grace.
    /// @dev Stricter than the price, which is live past the grace on the round standing then; `CuratorTerms` never reads it.
    function creditOpen() external view virtual returns (bool) {
        (uint256 p, uint256 updated, bool up, uint256 startedAt) = _spot();
        return p != 0 && _live(up, startedAt, updated);
    }

    /* ============================== INTERNALS ============================== */

    /// @dev The latest fit round's price while the sequencer is up and strictly past its grace, else 0.
    function _lit() internal view virtual returns (uint256) {
        (uint256 p,, bool up, uint256 startedAt) = _spot();
        return SequencerUptime.pastGrace(up, startedAt, GRACE) ? p : 0;
    }

    /// @dev The settle twin: the highest answer since HOLD ago, framed once, under `x`, the latest pricing nonzero; an unframable high is doubt, so false.
    function _heldBelow(uint256 x) internal view returns (bool) {
        if (x == 0) return false; // nothing prices under zero, so the genesis probe walks nothing
        (bool ok, uint256 last, uint256 hi) = _window();
        if (!ok) return false;
        uint256 high = _frame(hi);
        return high != 0 && _frame(last) != 0 && high < x;
    }

    /// @dev The latest answer and the highest since HOLD ago, every round printed past the grace, the latest through `_live`; not ok on any doubt.
    function _window() internal view returns (bool ok, uint256 last, uint256 hi) {
        if (block.timestamp < HOLD) return (false, 0, 0);
        (bool up, uint256 startedAt) = SequencerUptime.status(SEQUENCER_FEED);
        uint80 id;
        uint256 upd;
        (id, last, upd) = ChainlinkDataFeed.latestRound(FEED, MAX_STALENESS);
        if (last == 0 || !_live(up, startedAt, upd)) return (false, 0, 0);
        uint256 from = block.timestamp - HOLD;
        if (upd <= from) return (true, last, last); // the latest round has stood the whole window
        (ok, hi) = _walk(id, upd, last, from, startedAt + GRACE);
    }

    /// @dev Back from round `id`, stamped `upd`, to the round standing at `from`, keeping the highest answer; not ok on any doubt or past MAX_HOLD_ROUNDS.
    /// @dev HAND-ROLLED: no audited library walks a Chainlink feed's round history.
    function _walk(uint80 id, uint256 upd, uint256 hi, uint256 from, uint256 fresh) internal view returns (bool, uint256) {
        for (uint256 i; i < MAX_HOLD_ROUNDS; ++i) {
            if (uint64(id) <= 1) return (false, 0); // a proxy's id carries its phase above 64 bits: the round before sits in another aggregator
            --id;
            (uint256 a, uint256 u) = ChainlinkDataFeed.pastRound(FEED, id);
            if (a == 0 || u > upd || u < fresh) return (false, 0);
            if (a > hi) hi = a;
            if (u <= from) return (true, hi);
            upd = u;
        }
        return (false, 0);
    }

    /// @dev The latest round's price, 0 when unfit or the sequencer is down, and its stamp; the uptime read rides along.
    function _spot() internal view returns (uint256 p, uint256 updated, bool up, uint256 startedAt) {
        (up, startedAt) = SequencerUptime.status(SEQUENCER_FEED);
        if (!up) return (0, 0, false, 0);
        uint256 usd;
        (usd, updated) = ChainlinkDataFeed.latest(FEED, MAX_STALENESS);
        p = _frame(usd);
    }

    /// @dev `usd` at the hub's frame, floored once, or 0 for a zero or absurd answer: closed, not a panic.
    function _frame(uint256 usd) internal view returns (uint256) {
        if (usd == 0 || usd > type(uint256).max / PRICE_NUM) return 0;
        return FullMath.mulDiv(usd, PRICE_NUM, PRICE_DEN);
    }

    /// @dev Past the grace, with the price round printed at or after the grace's end.
    function _live(bool up, uint256 startedAt, uint256 updated) internal view returns (bool) {
        uint256 g = GRACE;
        return SequencerUptime.pastGrace(up, startedAt, g) && updated >= startedAt + g;
    }
}
