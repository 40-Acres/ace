// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {Ace} from "../../src/ace/hub/Ace.sol";
import {MarketParams} from "../../src/ace/hub/Types.sol";
import {HeldOracleRecord} from "../../src/oracle/HeldOracleRecord.sol";
import {IPersistenceRecord} from "../../src/interfaces/IPersistenceRecord.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {MockAggregator} from "../mocks/MockAggregator.sol";
import {MockSequencerFeed} from "../mocks/MockSequencerFeed.sol";
import {AceFixtures} from "../utils/AceFixtures.sol";
import {WarpClock} from "../utils/WarpClock.sol";

/// @notice The record with its settle window exposed, for the twin against `NftAccountRecord`'s.
contract HeldOracleRecordHarness is HeldOracleRecord {
    constructor(address feed, address quote, address collateral, uint256 maxStaleness, address sequencerFeed, uint256 grace)
        HeldOracleRecord(feed, quote, collateral, maxStaleness, sequencerFeed, grace)
    {}

    /// @notice The copied window: whether it answered, the latest answer and the highest since HOLD ago.
    function window() external view returns (bool, uint256, uint256) {
        return _window();
    }
}

/// @notice The shared rig: AERO/USD at 8 decimals over an 18-decimal collateral, priced in a 6-decimal quote, with Base's staleness and grace.
abstract contract HeldRecordRig is WarpClock {
    uint256 internal constant STALE = 90_000; // the feed's heartbeat plus an hour
    uint256 internal constant SEQ_GRACE = 3600; // the post-restart wait
    uint256 internal constant HOLD = 30 minutes;
    uint256 internal constant K = 64;
    int256 internal constant HIGH = 1e8; // a dollar: over the trigger
    int256 internal constant LOW = 0.5e8; // fifty cents: under it

    MockERC20 internal usdc;
    MockERC20 internal aero;
    MockAggregator internal feed;
    MockSequencerFeed internal seq;
    HeldOracleRecordHarness internal rec;
    uint256 internal x; // the trigger rows ask against: the framed price at 80 cents

    function setUp() public virtual {
        _warpTo(10_000_000);
        usdc = new MockERC20("USD Coin", "USDC", 6);
        aero = new MockERC20("Aerodrome", "AERO", 18);
        feed = new MockAggregator(8, HIGH);
        seq = new MockSequencerFeed();
        seq.setStatus(0, 1); // up since the chain's first second
        rec = new HeldOracleRecordHarness(address(feed), address(usdc), address(aero), STALE, address(seq), SEQ_GRACE);
        x = _framed(0.8e8);
    }

    /// @dev The record's price at `usd8`: quote atoms per collateral atom at 2^96, floored once.
    function _framed(int256 usd8) internal pure returns (uint256) {
        return FullMath.mulDiv(uint256(usd8), (1 << 96) * 1e6, 1e8 * 1e18);
    }

    function _settleAt(uint256 level) internal view returns (bool) {
        return rec.persistedBelowSettle(address(usdc), address(aero), level);
    }

    function _settle() internal view returns (bool) {
        return _settleAt(x);
    }

    function _distress() internal view returns (bool) {
        return rec.persistedBelowDistress(address(usdc), address(aero), x);
    }

    function _min() internal view returns (uint256) {
        return rec.minPrice(address(usdc), address(aero));
    }

    /// @dev Every read is dark: zero prices, false below and above, and the settle twin false at any level.
    function _assertDark(string memory why) internal view {
        assertEq(_min(), 0, string.concat(why, ": minPrice"));
        assertEq(rec.lastObserved(address(usdc), address(aero)), 0, string.concat(why, ": lastObserved"));
        assertFalse(rec.persistedBelowDistress(address(usdc), address(aero), type(uint256).max), string.concat(why, ": distress"));
        assertFalse(rec.persistedAbove(address(usdc), address(aero), 0), string.concat(why, ": above"));
        assertFalse(_settleAt(type(uint256).max), string.concat(why, ": settle"));
    }

    /// @dev Every non-settle read is live at the latest round.
    function _assertLive(string memory why) internal view {
        uint256 p = _framed(feed.answer());
        assertEq(_min(), p, string.concat(why, ": minPrice"));
        assertEq(rec.lastObserved(address(usdc), address(aero)), p, string.concat(why, ": lastObserved"));
        assertTrue(rec.persistedBelowDistress(address(usdc), address(aero), p + 1), string.concat(why, ": distress"));
        assertTrue(rec.persistedAbove(address(usdc), address(aero), p - 1), string.concat(why, ": above"));
    }
}

/// @title HeldOracleRecordTest
/// @notice The frame, the exact pair, the constructor rails, and when the reads go dark: only down, inside the grace, or stale.
/// @notice M1: `minPrice` is the latest fit round, a zero-length window; right after the grace it is live with no fresh round.
contract HeldOracleRecordTest is HeldRecordRig {
    /* ============================== THE PINS AND THE FRAME ============================== */

    function test_TheConstantsAndThePins() public view {
        assertEq(rec.HOLD(), HOLD, "the hold");
        assertEq(rec.MAX_HOLD_ROUNDS(), K, "the walk's bound");
        assertEq(address(rec.FEED()), address(feed), "the feed");
        assertEq(rec.QUOTE(), address(usdc), "the quote");
        assertEq(rec.COLLATERAL(), address(aero), "the collateral");
        assertEq(rec.SEQUENCER_FEED(), address(seq), "the uptime feed");
        assertEq(rec.MAX_STALENESS(), STALE, "the staleness");
        assertEq(rec.GRACE(), SEQ_GRACE, "the grace");
    }

    /// @notice Every live read is the latest round framed once: quote atoms per collateral atom at 2^96.
    function test_TheFrame_IsTheLatestRoundFramedOnce() public {
        feed.pushAnswer(1.2345e8);
        uint256 p = _framed(1.2345e8);
        assertGt(p, 0, "premise: the price frames above zero");
        assertEq(_min(), p, "minPrice");
        assertEq(rec.lastObserved(address(usdc), address(aero)), p, "lastObserved");
        assertTrue(rec.persistedBelowDistress(address(usdc), address(aero), p + 1), "distress, one atom over the price");
        assertFalse(rec.persistedBelowDistress(address(usdc), address(aero), p), "distress, at the price");
        assertTrue(rec.persistedAbove(address(usdc), address(aero), p - 1), "above, one atom under the price");
        assertFalse(rec.persistedAbove(address(usdc), address(aero), p), "above, at the price");
    }

    /// @notice An answer too wide to frame reads closed, never a panic.
    function test_AnAbsurdAnswer_ReadsClosed() public {
        feed.pushAnswer(type(int256).max);
        assertEq(_min(), 0, "an absurd answer prices");
        assertFalse(rec.persistedBelowDistress(address(usdc), address(aero), type(uint256).max), "an absurd answer is in distress");
    }

    /// @notice The pair is exact and ordered: the inverse and any other pair answer false, and every read on them refuses `WrongPair`.
    function test_ThePairIsExact() public {
        assertTrue(rec.supportsPair(address(usdc), address(aero)), "the pair");
        assertFalse(rec.supportsPair(address(aero), address(usdc)), "the inverse");
        assertFalse(rec.supportsPair(address(usdc), address(0xBEEF)), "another collateral");
        assertFalse(rec.supportsPair(address(0xBEEF), address(aero)), "another quote");
        bytes4 w = HeldOracleRecord.WrongPair.selector;
        vm.expectRevert(w);
        rec.minPrice(address(aero), address(usdc));
        vm.expectRevert(w);
        rec.lastObserved(address(usdc), address(0xBEEF));
        vm.expectRevert(w);
        rec.persistedBelowDistress(address(aero), address(usdc), 1);
        vm.expectRevert(w);
        rec.persistedBelowSettle(address(aero), address(usdc), 1);
        vm.expectRevert(w);
        rec.persistedAbove(address(aero), address(usdc), 1);
    }

    /// @dev A fresh record on the rig's feeds at `stale` and `grace`.
    function _new(address f, address q, address c, uint256 stale, address s, uint256 grace) internal returns (HeldOracleRecord) {
        return new HeldOracleRecord(f, q, c, stale, s, grace);
    }

    /// @notice The rails: no zero address, no pair of one token, a staleness in (0, 2 days] and a grace in (0, 1 day]; the edges admit.
    function test_TheConstructorRails() public {
        (address f, address q, address c, address s) = (address(feed), address(usdc), address(aero), address(seq));
        bytes4 bad = HeldOracleRecord.BadParams.selector;
        vm.expectRevert(bad);
        _new(address(0), q, c, STALE, s, SEQ_GRACE);
        vm.expectRevert(bad);
        _new(f, address(0), c, STALE, s, SEQ_GRACE);
        vm.expectRevert(bad);
        _new(f, q, address(0), STALE, s, SEQ_GRACE);
        vm.expectRevert(bad);
        _new(f, q, c, STALE, address(0), SEQ_GRACE);
        vm.expectRevert(bad);
        _new(f, q, q, STALE, s, SEQ_GRACE);
        vm.expectRevert(bad);
        _new(f, q, c, 0, s, SEQ_GRACE);
        vm.expectRevert(bad);
        _new(f, q, c, 2 days + 1, s, SEQ_GRACE);
        vm.expectRevert(bad);
        _new(f, q, c, STALE, s, 0);
        vm.expectRevert(bad);
        _new(f, q, c, STALE, s, 1 days + 1);
        HeldOracleRecord edge = _new(f, q, c, 2 days, s, 1 days);
        assertEq(edge.MAX_STALENESS(), 2 days, "the staleness rail's top admits");
        assertEq(edge.GRACE(), 1 days, "the grace rail's top admits");
        assertEq(_new(f, q, c, 1, s, 1).GRACE(), 1, "the smallest dials admit");
    }

    /* ============================== WHEN THE READS GO DARK ============================== */

    /// @notice A down sequencer, a zero `startedAt` and a reverting uptime feed each darken every read; back up past the grace, all live.
    function test_DarkWhileTheSequencerIsDown() public {
        _assertLive("premise: up since genesis");
        seq.setStatus(1, _now() - 1 days);
        _assertDark("down");
        seq.setStatus(0, 0);
        _assertDark("a zero startedAt");
        seq.setStatus(0, 1);
        seq.setReverts(true);
        _assertDark("a reverting uptime feed");
        seq.setReverts(false);
        _assertLive("back up");
    }

    /// @notice Inside the grace every read is dark, at its exact end too; one second past it every price read is live.
    function test_DarkInsideTheGrace_LiveOneSecondPast() public {
        uint256 restart = _now();
        seq.setStatus(0, restart);
        _assertDark("the restart's own second");
        _warpTo(restart + SEQ_GRACE - 1);
        _assertDark("a second short of the grace");
        _warpTo(restart + SEQ_GRACE);
        _assertDark("at the grace's exact end");
        _warpTo(restart + SEQ_GRACE + 1);
        feed.setAnswer(HIGH); // keep the round fresh against the staleness
        _assertLive("a second past the grace");
    }

    /// @notice A round older than the staleness darkens every read, at one second past the bound; at the bound it still prices.
    function test_DarkOnceStale() public {
        uint256 printed = feed.updatedAt();
        _warpTo(printed + STALE);
        _assertLive("at the staleness bound");
        _warpTo(printed + STALE + 1);
        _assertDark("a second past it");
        feed.pushAnswer(HIGH);
        _assertLive("a fresh round");
    }

    /// @notice L-6: right after the grace, with no round printed since the restart, the price is LIVE; only the settle twin and credit wait.
    /// @dev `_live`'s round-after-the-grace test would darken borrow, refinance and extension for up to a heartbeat on a quiet feed.
    function test_LiveRightAfterTheGrace_WithNoFreshRound() public {
        uint256 printed = _now();
        feed.setAnswer(LOW);
        uint256 restart = printed + 1 hours;
        _warpTo(restart);
        seq.setStatus(0, restart);
        _warpTo(restart + SEQ_GRACE + 1);
        assertLt(feed.updatedAt(), restart + SEQ_GRACE, "premise: no round printed after the grace");
        _assertLive("past the grace, the standing round");
        assertFalse(rec.creditOpen(), "credit waits for a round printed past the grace");
        _warpBy(HOLD);
        assertFalse(_settle(), "the settle twin trusts no round from before the grace");
        feed.pushAnswer(LOW);
        assertTrue(rec.creditOpen(), "a fresh round opens credit");
        _warpBy(HOLD);
        assertTrue(_settle(), "a fresh round held the whole window settles");
    }

    /// @notice The genesis probes answer through every dark shape, so a market creates while the sequencer is down.
    function test_TheGenesisReadsAnswerWhileDark() public {
        seq.setStatus(1, _now());
        assertEq(_min(), 0, "premise: dark");
        assertFalse(_settleAt(0), "a zero trigger walks nothing");
        assertFalse(rec.persistedBelowDistress(address(usdc), address(aero), 0), "nothing is below zero");
        assertEq(rec.lastObserved(address(usdc), address(aero)), 0, "lastObserved answers");
    }

    /// @notice Genesis accepts the record on a band-on market, lit or dark, and names no unit scale it would have to match.
    function test_GenesisAcceptsIt_LitAndDark() public {
        (Ace ace,) = AceFixtures.newAceWithEscrow(AceFixtures.TREASURY);
        MarketParams memory p = AceFixtures.marketParams(address(usdc), address(aero));
        p.record = address(rec);
        p.minCoverageWad = 1.25e18;
        p.inventoryAsk = false;
        p.settleBountyBps = 0;
        (p.deleverageBandBps, p.deleverageTargetBps, p.deleverageStopBps, p.deleverageFloorEpsBps, p.deleverageProtocolBps) = (3000, 4000, 1000, 100, 100);
        ace.createMarket(p);
        seq.setStatus(1, _now());
        p.price = p.price / 2;
        ace.createMarket(p);
        (bool ok,) = address(rec).staticcall(abi.encodeWithSignature("UNIT_SCALE()"));
        assertFalse(ok, "the record declares a unit scale");
    }
}

/// @title HeldOracleRecordHoldTest
/// @notice The settle twin's hold, ported from `NftAccountRecordHold`: under the trigger on every round of the last HOLD and the one standing at its start.
/// @dev The defended direction is one-way: any round the walk cannot read or trust answers not yet, never settleable.
contract HeldOracleRecordHoldTest is HeldRecordRig {
    /// @dev A low history that settles: a round standing at the window's start, one inside it, and the latest; returns their ids and `t`, the start.
    function _layLow() internal returns (uint80 s, uint80 m, uint80 l, uint256 t) {
        t = _now() + 2 hours;
        feed.pushAt(LOW, t);
        s = feed.roundId();
        feed.pushAt(LOW, t + 10 minutes);
        m = feed.roundId();
        feed.pushAt(LOW, t + 20 minutes);
        l = feed.roundId();
        _warpTo(t + HOLD);
        assertTrue(_settle(), "premise: the clean history settles");
    }

    function _restore(uint80 id, uint256 stamp) internal {
        feed.setPastRound(id, LOW, stamp, stamp, id);
        assertTrue(_settle(), "premise: restored, the history settles again");
    }

    function test_AFreshDrop_SettlesOnlyOnceItHasHeldThirtyMinutes() public {
        _warpBy(2 hours);
        feed.pushAnswer(LOW);
        uint256 t = _now();
        assertTrue(_distress(), "the distress twin answers at once");
        assertFalse(_settle(), "a fresh drop seizes nothing");
        _warpTo(t + HOLD - 1);
        assertFalse(_settle(), "a second short: the dollar round still stood at the window's start");
        _warpTo(t + HOLD);
        assertTrue(_settle(), "held the whole window: settleable");
        assertTrue(_distress(), "and still in distress");
    }

    function test_ARecoveryInsideTheWindow_ResetsIt() public {
        _warpBy(2 hours);
        feed.pushAnswer(LOW);
        uint256 t = _now();
        _warpTo(t + 10 minutes);
        feed.pushAnswer(HIGH);
        _warpTo(t + 20 minutes);
        feed.pushAnswer(LOW);
        uint256 t3 = _now();
        _warpTo(t + HOLD);
        assertTrue(_distress(), "under the trigger now");
        assertFalse(_settle(), "the recovery round sits inside the window");
        _warpTo(t3 + HOLD);
        assertTrue(_settle(), "thirty minutes after the last recovery");
    }

    function test_TheHighestRoundGoverns_FramedOnce() public {
        uint256 t = _now() + 2 hours;
        feed.pushAt(0.6e8, t);
        feed.pushAt(0.79e8, t + 5 minutes);
        feed.pushAt(0.5e8, t + 10 minutes);
        _warpTo(t + HOLD);
        uint256 hi = _framed(0.79e8);
        assertFalse(_settleAt(hi), "at the highest round's price: not below it");
        assertTrue(_settleAt(hi + 1), "one atom over it: every round was below");
        assertFalse(_settleAt(_framed(0.6e8)), "the standing round's price alone would not do");
    }

    function test_SettleImpliesDistress_AtTheEdge() public {
        uint256 t = _now() + 2 hours;
        feed.pushAt(LOW, t);
        _warpTo(t + HOLD);
        assertTrue(_settle(), "premise: held");
        feed.pushAnswer(HIGH);
        assertFalse(_distress(), "a recovery print clears distress");
        assertFalse(_settle(), "and the hold with it");
    }

    function test_APhaseStartInsideTheWindow_AnswersFalse() public {
        _warpBy(2 hours);
        feed.setAnswer(LOW); // round 1, re-stamped now
        uint256 t = _now();
        assertFalse(_settle(), "round 1 inside the window: nothing to walk back to");
        _warpTo(t + HOLD);
        assertTrue(_settle(), "round 1 has stood the whole window");
        uint80 first = uint80((uint256(2) << 64) + 1);
        feed.setRound(first, LOW, _now(), _now(), first);
        assertFalse(_settle(), "a proxy phase's first round inside the window");
        _warpBy(HOLD);
        assertTrue(_settle(), "it has stood the whole window");
        feed.pushAnswer(LOW);
        assertTrue(_settle(), "its successor walks back to it inside the same phase");
    }

    function test_EveryUnfitPastRound_AnswersFalse() public {
        (uint80 s, uint80 m, uint80 l, uint256 t) = _layLow();
        uint256 ms = t + 10 minutes;
        feed.setPastRound(m, 0, ms, ms, m);
        assertFalse(_settle(), "a zero answer");
        feed.setPastRound(m, -1, ms, ms, m);
        assertFalse(_settle(), "a negative answer");
        feed.setPastRound(m, type(int256).max, ms, ms, m);
        assertFalse(_settle(), "an answer too large to frame");
        feed.setPastRound(m, LOW, 0, 0, m);
        assertFalse(_settle(), "a zero stamp");
        feed.setPastRound(m, LOW, _now() + 1, _now() + 1, m);
        assertFalse(_settle(), "a stamp ahead of the chain");
        feed.setPastRound(m, LOW, ms, ms, m - 1);
        assertFalse(_settle(), "an incomplete round");
        feed.setPastRound(m, LOW, t + 25 minutes, t + 25 minutes, m);
        assertFalse(_settle(), "stamped after the round that follows it");
        _restore(m, ms);
        feed.deletePastRound(m);
        assertFalse(_settle(), "a round the feed has no data for");
        _restore(m, ms);
        vm.mockCall(address(feed), abi.encodeCall(MockAggregator.getRoundData, (m)), abi.encode(m + 7, LOW, ms, ms, m + 7));
        assertFalse(_settle(), "an answer for another round");
        vm.clearMockedCalls();
        assertTrue(_settle(), "premise: unmocked, it settles again");
        feed.setHistoryReverts(true);
        assertFalse(_settle(), "a reverting history read");
        feed.setHistoryReverts(false);
        feed.setPastRound(s, 0, t, t, s);
        assertFalse(_settle(), "an unfit standing round");
        feed.deletePastRound(s);
        assertFalse(_settle(), "a missing standing round");
        _restore(s, t);
        assertEq(feed.roundId(), l, "premise: the latest round never moved");
    }

    function test_RoundsFromInsideTheGrace_AreNotTrusted() public {
        uint256 restart = _now() + 1 hours;
        uint256 fresh = restart + SEQ_GRACE;
        seq.setStatus(0, restart);
        feed.pushAt(LOW, fresh - 1);
        _warpTo(fresh + HOLD + 100);
        assertFalse(_settle(), "the latest round was printed inside the grace");
        feed.pushAt(LOW, fresh + 200);
        assertTrue(_distress(), "premise: past the grace, distress answers");
        assertFalse(_settle(), "the round standing at the window's start was printed inside the grace");
        _warpTo(fresh + 200 + HOLD);
        assertTrue(_settle(), "a round printed past the grace has stood the whole window");
    }

    function test_TheWalkReadsAtMostKRounds_AndOnlyDelays() public {
        uint256 t = _now() + 2 hours;
        feed.pushAt(LOW, t);
        for (uint256 i = 1; i <= K; ++i) {
            feed.pushAt(LOW, t + i);
        }
        _warpTo(t + HOLD);
        assertTrue(_settle(), "K rounds inside the window: settleable");
        feed.pushAt(LOW, t + K + 1);
        assertFalse(_settle(), "one more round inside the window: not yet");
        _warpTo(t + K + 1 + HOLD);
        assertTrue(_settle(), "once the window quiets, it settles");
    }

    function test_AZeroTrigger_ReadsNoHistory() public {
        _warpBy(2 hours);
        feed.pushAnswer(LOW);
        vm.expectCall(address(feed), abi.encodeWithSelector(MockAggregator.getRoundData.selector), 0);
        assertFalse(_settleAt(0), "nothing prices below zero");
    }

    function test_GasStarvation_NeverAnswersTrue() public {
        uint256 t = _now() + 2 hours;
        feed.pushAt(HIGH, t);
        for (uint256 i = 1; i <= K - 1; ++i) {
            feed.pushAt(LOW, t + i);
        }
        _warpTo(t + HOLD);
        bytes memory q = abi.encodeCall(IPersistenceRecord.persistedBelowSettle, (address(usdc), address(aero), x));
        uint256 g0 = gasleft();
        assertFalse(_settle(), "premise: the fed answer is not yet");
        uint256 need = g0 - gasleft();
        uint256 step = need / 300 + 1;
        for (uint256 g = 2000; g < need + 50_000; g += step) {
            (bool ok, bytes memory ret) = address(rec).staticcall{gas: g}(q);
            if (ok && ret.length >= 32) assertEq(abi.decode(ret, (uint256)), 0, "a starved walk answered true");
        }
    }

    function test_RoundsSharingAStamp_AreInOrder() public {
        uint256 t = _now() + 2 hours;
        feed.pushAt(LOW, t);
        feed.pushAt(LOW, t + 10 minutes);
        feed.pushAt(LOW, t + 10 minutes);
        feed.pushAt(LOW, t + 20 minutes);
        feed.pushAt(LOW, t + 20 minutes);
        _warpTo(t + HOLD);
        assertTrue(_settle(), "equal stamps are in order");
    }

    function test_AnOutOfOrderStampDeepInTheWalk_AnswersFalse() public {
        uint256 t = _now() + 2 hours;
        feed.pushAt(LOW, t);
        feed.pushAt(LOW, t + 10 minutes);
        uint80 late = feed.roundId();
        feed.pushAt(LOW, t + 5 minutes);
        feed.pushAt(LOW, t + 20 minutes);
        _warpTo(t + HOLD);
        assertFalse(_settle(), "the second read is stamped after the first: not yet");
        feed.setPastRound(late, LOW, t + 5 minutes, t + 5 minutes, late);
        assertTrue(_settle(), "re-stamped in order, the same history settles");
    }

    function test_ARoundStampedAtTheGracesEnd_IsTrusted() public {
        uint256 restart = _now() + 1 hours;
        uint256 fresh = restart + SEQ_GRACE;
        seq.setStatus(0, restart);
        feed.pushAt(LOW, fresh);
        uint80 s = feed.roundId();
        feed.pushAt(LOW, fresh + 200);
        _warpTo(fresh + HOLD + 100);
        assertTrue(_settle(), "a standing round stamped at the grace's end is trusted");
        feed.setPastRound(s, LOW, fresh - 1, fresh - 1, s);
        assertFalse(_settle(), "one second inside the grace: not trusted");
    }

    function test_ASequencerOutage_ClosesAHeldHistory() public {
        _layLow();
        uint256 up = _now() - 2 days;
        seq.setStatus(1, up);
        assertFalse(_settle(), "a down sequencer seizes nothing");
        seq.setStatus(0, 0);
        assertFalse(_settle(), "a zero startedAt reads down");
        seq.setStatus(0, up);
        seq.setReverts(true);
        assertFalse(_settle(), "a reverting uptime feed reads down");
        seq.setReverts(false);
        seq.setStatus(0, _now() - 10 minutes);
        assertFalse(_settle(), "a restart inside its grace");
        seq.setStatus(0, up);
        assertTrue(_settle(), "back up past the grace: settles again");
    }

    function test_TheWalkNeverReadsBelowAPhasesFirstRound() public {
        _warpBy(2 hours);
        uint256 old = _now() - 1 hours;
        feed.setAnswer(LOW);
        feed.setPastRound(0, LOW, old, old, 0);
        assertFalse(_settle(), "round 0 is never read");
        uint80 first = uint80((uint256(2) << 64) + 1);
        feed.setRound(first, LOW, _now(), _now(), first);
        feed.setPastRound(first - 1, LOW, old, old, first - 1);
        assertFalse(_settle(), "a proxy phase's round 0 is never read");
        feed.setRound(0, LOW, _now(), _now(), 0);
        assertFalse(_settle(), "a latest round numbered zero walks nothing");
    }

    /// @notice The hold against its statement: settleable exactly when the highest round since HOLD ago, with the one standing then, frames under the level.
    function testFuzz_TheHold_MatchesItsStatement(uint256 seed, uint8 count, uint256 level, uint256 wait) public {
        uint256 n = bound(count, 1, 8);
        int256[] memory ans = new int256[](n + 1);
        uint256[] memory at = new uint256[](n + 1);
        (ans[0], at[0]) = (feed.answer(), feed.updatedAt());
        uint256 t = _now() + 1 hours;
        for (uint256 i = 1; i <= n; ++i) {
            t += bound(uint256(keccak256(abi.encode(seed, i, "gap"))), 0, 25 minutes);
            ans[i] = int256(bound(uint256(keccak256(abi.encode(seed, i, "px"))), 0.3e8, 1.5e8));
            at[i] = t;
            feed.pushAt(ans[i], t);
        }
        _warpTo(t + bound(wait, 0, 50 minutes));
        uint256 lvl = bound(level, 1, _framed(2e8));
        uint256 from = _now() - HOLD;
        int256 hi;
        bool found;
        for (uint256 j = n + 1; j > 0; --j) {
            if (ans[j - 1] > hi) hi = ans[j - 1];
            if (at[j - 1] <= from) {
                found = true;
                break;
            }
        }
        bool got = _settleAt(lvl);
        assertEq(got, found && _framed(hi) < lvl, "the hold answers its statement");
        if (got) assertTrue(rec.persistedBelowDistress(address(usdc), address(aero), lvl), "settle implies distress");
    }
}

/// @title HeldOracleRecordHoldEarlyTest
/// @notice On a chain younger than HOLD the settle twin answers false, never panics.
contract HeldOracleRecordHoldEarlyTest is WarpClock {
    function test_BeforeTheChainHasRunAHold_AnswersFalseNotAPanic() public {
        _warpTo(1000);
        MockAggregator feed = new MockAggregator(8, 0.5e8);
        MockSequencerFeed seq = new MockSequencerFeed();
        seq.setStatus(0, 1);
        MockERC20 q = new MockERC20("USD Coin", "USDC", 6);
        MockERC20 c = new MockERC20("Aerodrome", "AERO", 18);
        HeldOracleRecord rec = new HeldOracleRecord(address(feed), address(q), address(c), 1 days, address(seq), 60);
        assertGt(rec.lastObserved(address(q), address(c)), 0, "premise: the record prices");
        assertFalse(rec.persistedBelowSettle(address(q), address(c), type(uint256).max), "younger than HOLD: false, not a panic");
        _warpTo(30 minutes);
        assertFalse(rec.persistedBelowSettle(address(q), address(c), type(uint256).max), "at HOLD: round 1 stands only since 1000");
        _warpTo(1000 + 30 minutes);
        assertTrue(rec.persistedBelowSettle(address(q), address(c), type(uint256).max), "round 1 has stood the whole window");
    }
}

/// @title HeldOracleRecordEdgeTest
/// @notice The edges the reads turn on: the grace's end on the latest round, credit's dark shapes, a restart ahead of the chain, and feed faults.
contract HeldOracleRecordEdgeTest is HeldRecordRig {
    /// @notice A latest round stamped at the grace's exact end opens credit and holds the settle twin; stamped one second inside, neither.
    /// @dev The price reads take the standing round past the grace either way: only credit and the settle twin ask when it printed.
    function test_ALatestRoundAtTheGracesEnd_IsTrusted_OneSecondInsideIsNot() public {
        uint256 restart = _now() + 1 hours;
        uint256 fresh = restart + SEQ_GRACE;
        seq.setStatus(0, restart);
        _warpTo(fresh);
        feed.pushAnswer(LOW);
        uint80 id = feed.roundId();
        assertFalse(rec.creditOpen(), "at the grace's exact end the sequencer is not past it");
        _warpTo(fresh + 1);
        assertTrue(rec.creditOpen(), "a round stamped at the grace's end does not open credit");
        feed.setRound(id, LOW, fresh - 1, fresh - 1, id);
        assertFalse(rec.creditOpen(), "a round stamped a second inside the grace opens credit");
        _assertLive("the price reads take the standing round past the grace");
        feed.setRound(id, LOW, fresh, fresh, id);
        _warpTo(fresh + HOLD);
        assertTrue(_settle(), "a latest round stamped at the grace's end, held the whole window, does not settle");
        feed.setRound(id, LOW, fresh - 1, fresh - 1, id);
        assertFalse(_settle(), "a latest round stamped a second inside the grace settles");
    }

    /// @notice Credit is closed on every dark shape of the uptime feed and of the latest round, and reopens on a fit round past the grace.
    function test_CreditOpen_IsClosedOnEveryDarkShape() public {
        assertTrue(rec.creditOpen(), "premise: up since genesis, on a fresh round");
        seq.setStatus(1, _now() - 1 days);
        assertFalse(rec.creditOpen(), "down");
        seq.setStatus(0, 0);
        assertFalse(rec.creditOpen(), "a zero startedAt");
        seq.setStatus(0, _now() + 1);
        assertFalse(rec.creditOpen(), "a restart stamped ahead of the chain");
        seq.setStatus(0, 1);
        seq.setReverts(true);
        assertFalse(rec.creditOpen(), "a reverting uptime feed");
        seq.setReverts(false);
        uint80 id = feed.roundId();
        int256[3] memory unfit = [int256(0), int256(-1), type(int256).max];
        for (uint256 i; i < unfit.length; ++i) {
            feed.setAnswer(unfit[i]);
            assertFalse(rec.creditOpen(), "an unfit answer");
        }
        feed.setRound(id, HIGH, _now(), _now(), id - 1);
        assertFalse(rec.creditOpen(), "an incomplete round");
        feed.setRound(id, HIGH, _now() + 1, _now() + 1, id);
        assertFalse(rec.creditOpen(), "a round stamped ahead of the chain");
        feed.setRound(id, HIGH, _now(), _now(), id);
        _warpBy(STALE + 1);
        assertFalse(rec.creditOpen(), "a stale round");
        feed.pushAnswer(HIGH);
        assertTrue(rec.creditOpen(), "CONTROL: a fresh fit round reopens credit");
    }

    /// @notice A restart stamped ahead of the chain is not past any grace: every read is dark, a held low history included, and none panics.
    function test_AStartedAtAheadOfTheChain_DarkensEveryRead() public {
        uint256 t = _now() + 2 hours;
        feed.pushAt(LOW, t);
        _warpTo(t + HOLD);
        assertTrue(_settle(), "premise: the low history is held");
        seq.setStatus(0, _now() + 1);
        _assertDark("a restart a second ahead");
        seq.setStatus(0, _now() + 30 days);
        _assertDark("a restart a month ahead");
        seq.setStatus(0, 1);
        assertTrue(_settle(), "CONTROL: back to the genesis restart, the history settles");
    }

    /// @notice A latest round that is zero, negative, incomplete or stamped ahead of the chain darkens every read; restored, every read is live.
    function test_AnUnfitLatestRound_DarkensEveryRead() public {
        uint80 id = feed.roundId();
        uint256 at = feed.updatedAt();
        feed.setRound(id, 0, at, at, id);
        _assertDark("a zero answer");
        feed.setRound(id, -1, at, at, id);
        _assertDark("a negative answer");
        feed.setRound(id, HIGH, at, at, id - 1);
        _assertDark("an incomplete round");
        feed.setRound(id, HIGH, _now() + 1, _now() + 1, id);
        _assertDark("a round stamped ahead of the chain");
        feed.setRound(id, HIGH, at, at, id);
        _assertLive("CONTROL: restored");
    }

    /// @notice A price feed whose latest read reverts darkens every read and closes credit, rather than reverting them.
    function test_AFeedThatReverts_DarkensEveryRead() public {
        vm.mockCallRevert(address(feed), abi.encodeWithSelector(MockAggregator.latestRoundData.selector), "feed down");
        _assertDark("a reverting feed");
        assertFalse(rec.creditOpen(), "a reverting feed opens credit");
        vm.clearMockedCalls();
        _assertLive("CONTROL: the feed back");
    }

    /// @notice A return too short to decode reverts the read by design, from the price feed, the uptime feed, or a past round in the walk.
    function test_AShortReturn_RevertsTheRead() public {
        bytes memory short = abi.encode(uint256(1));
        vm.mockCall(address(feed), abi.encodeWithSelector(MockAggregator.latestRoundData.selector), short);
        vm.expectRevert();
        rec.minPrice(address(usdc), address(aero));
        vm.expectRevert();
        rec.creditOpen();
        vm.expectRevert();
        rec.persistedBelowSettle(address(usdc), address(aero), x);
        vm.clearMockedCalls();
        vm.mockCall(address(seq), abi.encodeWithSelector(MockSequencerFeed.latestRoundData.selector), short);
        vm.expectRevert();
        rec.minPrice(address(usdc), address(aero));
        vm.clearMockedCalls();
        _warpBy(2 hours);
        feed.pushAnswer(LOW);
        vm.mockCall(address(feed), abi.encodeWithSelector(MockAggregator.getRoundData.selector), short);
        vm.expectRevert();
        rec.persistedBelowSettle(address(usdc), address(aero), x);
    }

    /// @notice The settle twin at the staleness bound: a held latest round settles at exactly the bound and is dark a second past it.
    function test_TheSettleTwin_AtTheStalenessBound() public {
        uint256 t = _now() + 2 hours;
        feed.pushAt(LOW, t);
        _warpTo(t + STALE);
        assertTrue(_settle(), "a held round at exactly the staleness bound does not settle");
        _warpTo(t + STALE + 1);
        assertFalse(_settle(), "a stale round settles");
    }

    /// @notice A window of 65 rounds reads exactly the cap's 64 past rounds and answers not yet: the walk never reads past its bound.
    function test_TheWalkStopsAtTheCap() public {
        uint256 t = _now() + 2 hours;
        feed.pushAt(LOW, t);
        for (uint256 i = 1; i <= K + 1; ++i) {
            feed.pushAt(LOW, t + i);
        }
        _warpTo(t + HOLD);
        vm.expectCall(address(feed), abi.encodeWithSelector(MockAggregator.getRoundData.selector), uint64(K));
        assertFalse(_settle(), "a window past the cap settles");
    }

    /// @notice The settle twin needs the latest round to frame nonzero, so it implies distress: a high that frames under the level is not enough.
    /// @dev Whole-unit quote over a 36-decimal collateral, so a dollar frames to zero and only an answer near 1.3e15 frames to one atom.
    function test_TheSettleTwin_NeedsTheLatestRoundToFrame() public {
        MockERC20 q0 = new MockERC20("Whole", "WHL", 0);
        MockERC20 c36 = new MockERC20("Fine", "FIN", 36);
        MockAggregator f = new MockAggregator(8, 2e15);
        HeldOracleRecordHarness r = new HeldOracleRecordHarness(address(f), address(q0), address(c36), STALE, address(seq), SEQ_GRACE);
        assertEq(r.lastObserved(address(q0), address(c36)), 1, "premise: the standing answer frames to one atom");
        _warpBy(2 hours);
        f.pushAnswer(1e8);
        _warpBy(10 minutes);
        assertEq(r.lastObserved(address(q0), address(c36)), 0, "premise: the latest answer frames to zero");
        (bool ok,, uint256 hi) = r.window();
        assertTrue(ok && hi == 2e15, "premise: the window answers, its high the standing round");
        assertFalse(r.persistedBelowSettle(address(q0), address(c36), 2), "the settle twin answered on a latest round that frames to zero");
        assertFalse(r.persistedBelowDistress(address(q0), address(c36), 2), "premise: distress is dark there");
        uint80 id = f.roundId();
        f.setRound(id, 2e15, _now() - 10 minutes, _now() - 10 minutes, id);
        assertTrue(r.persistedBelowSettle(address(q0), address(c36), 2), "CONTROL: with the latest framing to one atom, the window settles");
    }
}
