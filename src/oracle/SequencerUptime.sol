// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import {IAggregatorV3} from "../interfaces/IAggregatorV3.sol";

/// @title SequencerUptime
/// @notice The L2 sequencer-uptime predicate over a Chainlink-shaped uptime feed: `answer` 0 is up, 1 is down.
/// @notice No setters and no owner: the feed and the grace are the caller's immutables.
/// @dev An uptime feed prints only on a status change, so an old `updatedAt` is normal and is never a staleness test here.
/// @dev A reverting feed and a zero `startedAt` both answer DOWN, never up since the epoch.
/// @dev A return too short to decode is not caught: it reverts the caller's read rather than answering down.
library SequencerUptime {
    /// @notice Whether the feed says the sequencer is up, and since when.
    /// @param feed The uptime feed.
    /// @return up True when the call answered, `answer == 0` and `startedAt != 0`.
    /// @return startedAt When the current status began; zero when not up.
    function status(address feed) internal view returns (bool up, uint256 startedAt) {
        try IAggregatorV3(feed).latestRoundData() returns (uint80, int256 answer, uint256 started, uint256, uint80) {
            if (started == 0 || answer != 0) return (false, 0);
            return (true, started);
        } catch {
            return (false, 0);
        }
    }

    /// @notice Up AND strictly past `grace` since it came up: at the exact grace boundary the gate is still closed.
    /// @dev A `startedAt` in the future is not past any grace, so it answers false rather than underflowing.
    /// @param feed The uptime feed.
    /// @param grace Seconds the sequencer must have been up.
    /// @return Whether the grace has run out on an up sequencer.
    function isUp(address feed, uint256 grace) internal view returns (bool) {
        (bool up, uint256 s) = status(feed);
        return pastGrace(up, s, grace);
    }

    /// @notice The grace half of `isUp`, for a caller that already read `status`.
    /// @param up The status read.
    /// @param startedAt When that status began.
    /// @param grace Seconds the sequencer must have been up.
    /// @return Whether an up sequencer is strictly past its grace.
    function pastGrace(bool up, uint256 startedAt, uint256 grace) internal view returns (bool) {
        return up && block.timestamp > startedAt && block.timestamp - startedAt > grace;
    }
}
