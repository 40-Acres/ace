// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

/// @notice A Chainlink L2 sequencer uptime feed: `answer` 0 is up, 1 is down, `startedAt` is when that status began.
contract MockSequencerFeed {
    int256 public answer;
    uint256 public startedAt;
    bool public reverts;

    constructor() {
        startedAt = block.timestamp;
    }

    function setStatus(int256 a, uint256 started) external {
        (answer, startedAt) = (a, started);
    }

    function setReverts(bool r) external {
        reverts = r;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        require(!reverts, "sequencer feed down");
        return (1, answer, startedAt, startedAt, 1);
    }
}
