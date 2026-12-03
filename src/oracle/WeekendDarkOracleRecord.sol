// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import {ReopenHeldOracleRecord} from "./ReopenHeldOracleRecord.sol";

/// @title WeekendDarkOracleRecord
/// @notice `ReopenHeldOracleRecord` for a feed that keeps market hours: also dark from Saturday 00:00 to Monday 01:30 UTC, whatever the feed prints.
/// @notice In that window every price read and `creditOpen` answer dark before any feed call: no crank, borrow, extension or withdrawal, and no band-on take.
/// @notice The settle twin is `HeldOracleRecord`'s, ungated; every recorded take reads `minPrice`, so no market settles on this record in the window.
contract WeekendDarkOracleRecord is ReopenHeldOracleRecord {
    bool public constant WEEKEND_DARK = true; // this class's mark: only a weekend-dark record answers it
    uint256 public constant WINDOW_START = 2 days; // the window opens Saturday 00:00 UTC, two days into the epoch's Thursday-based week
    uint256 public constant WINDOW_LENGTH = 49 hours + 30 minutes; // and closes Monday 01:30 UTC

    /// @dev `ReopenHeldOracleRecord`'s arguments and rails.
    constructor(address feed, address quote, address collateral, uint256 maxStaleness, address sequencerFeed, uint256 grace, uint256 holdGap)
        ReopenHeldOracleRecord(feed, quote, collateral, maxStaleness, sequencerFeed, grace, holdGap)
    {}

    /// @dev Closed in the window, else the reopen-held test.
    function _creditOpen() internal view override returns (bool) {
        return !_inWindow() && super._creditOpen();
    }

    /// @dev Zero in the window, read before any call, else the reopen-held price.
    function _lit() internal view override returns (uint256) {
        if (_inWindow()) return 0;
        return super._lit();
    }

    /// @dev Whether the window darkens now: the seconds since Saturday 00:00 UTC under its length; a timestamp plus five days cannot overflow.
    /// @dev HAND-ROLLED: solady's `DateTimeLib.weekday` answers the day alone, and the window needs the second of the week.
    function _inWindow() internal view returns (bool) {
        unchecked {
            return (block.timestamp + (7 days - WINDOW_START)) % 7 days < WINDOW_LENGTH;
        }
    }
}
