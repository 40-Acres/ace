// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

/// @notice A Chainlink-shaped price feed with every field settable, and the round history `getRoundData` reads.
/// @dev Every write of the latest round also writes its id into the history; `setPastRound` writes history alone.
contract MockAggregator {
    struct Round {
        int256 answer;
        uint256 startedAt;
        uint256 updatedAt;
        uint80 answeredInRound;
        bool set;
    }

    uint8 public decimals;
    int256 public answer;
    uint256 public startedAt;
    uint256 public updatedAt;
    uint80 public roundId = 1;
    uint80 public answeredInRound = 1;
    bool public historyReverts; // a fault: every `getRoundData` reverts
    mapping(uint80 => Round) internal _history;

    constructor(uint8 d, int256 a) {
        decimals = d;
        answer = a;
        startedAt = block.timestamp;
        updatedAt = block.timestamp;
        _record();
    }

    /// @notice Re-stamp the latest round now at `a`; its id does not move.
    function setAnswer(int256 a) external {
        answer = a;
        updatedAt = block.timestamp;
        _record();
    }

    function setRound(uint80 id, int256 a, uint256 started, uint256 updated, uint80 answeredIn) external {
        (roundId, answer, startedAt, updatedAt, answeredInRound) = (id, a, started, updated, answeredIn);
        _record();
    }

    /// @notice Print a new round now at `a`: the id steps by one and the round completes in itself.
    function pushAnswer(int256 a) external {
        roundId += 1;
        (answer, startedAt, updatedAt, answeredInRound) = (a, block.timestamp, block.timestamp, roundId);
        _record();
    }

    /// @notice Print a new round at `a` stamped `updated`, the id stepping by one, for a history laid down without warping.
    function pushAt(int256 a, uint256 updated) external {
        roundId += 1;
        (answer, startedAt, updatedAt, answeredInRound) = (a, updated, updated, roundId);
        _record();
    }

    /// @notice Write one past round without touching the latest, for an unfit-history row.
    function setPastRound(uint80 id, int256 a, uint256 started, uint256 updated, uint80 answeredIn) external {
        _history[id] = Round(a, started, updated, answeredIn, true);
    }

    /// @notice Forget one past round, so `getRoundData` refuses it as a feed with no data there does.
    function deletePastRound(uint80 id) external {
        delete _history[id];
    }

    function setHistoryReverts(bool r) external {
        historyReverts = r;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (roundId, answer, startedAt, updatedAt, answeredInRound);
    }

    /// @notice A past round as written; a round never written reverts, as a Chainlink aggregator with no data there does.
    function getRoundData(uint80 id) external view returns (uint80, int256, uint256, uint256, uint80) {
        if (historyReverts) revert("history down");
        Round memory r = _history[id];
        if (!r.set) revert("No data present");
        return (id, r.answer, r.startedAt, r.updatedAt, r.answeredInRound);
    }

    function _record() internal {
        _history[roundId] = Round(answer, startedAt, updatedAt, answeredInRound, true);
    }
}
