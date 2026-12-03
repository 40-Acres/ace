// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {Ace} from "../../src/ace/hub/Ace.sol";
import {NoRecordPrice} from "../../src/ace/hub/Borrower.sol";
import {Constants} from "../../src/ace/hub/Constants.sol";
import {Loan, MarketParams, OpenBounds} from "../../src/ace/hub/Types.sol";
import {IAggregatorV3} from "../../src/interfaces/IAggregatorV3.sol";
import {HeldOracleRecord} from "../../src/oracle/HeldOracleRecord.sol";
import {ReopenHeldOracleRecord} from "../../src/oracle/ReopenHeldOracleRecord.sol";
import {WeekendDarkOracleRecord} from "../../src/oracle/WeekendDarkOracleRecord.sol";
import {AceVault} from "../../src/vault/AceVault.sol";
import {CapListing, ProductConfig} from "../../src/vault/libraries/AceVaultCaps.sol";
import {BorrowRequest, VaultConfig} from "../../src/vault/libraries/AceVaultFlows.sol";
import {BandedCuratorTerms} from "../../src/vault/curated/BandedCuratorTerms.sol";
import {CuratorTermsConfig, Listing, Row} from "../../src/vault/curated/CuratorTerms.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {MockAggregator} from "../mocks/MockAggregator.sol";
import {MockSequencerFeed} from "../mocks/MockSequencerFeed.sol";
import {AceFixtures} from "../utils/AceFixtures.sol";
import {AceReader} from "../utils/AceReader.sol";
import {BandedVaults} from "../utils/BandedVaults.sol";
import {VaultSeed} from "../utils/VaultSeed.sol";
import {WarpClock} from "../utils/WarpClock.sol";

/// @notice The weeks the tests run in: a Saturday 00:00 UTC each, and when its 24/5 session closes on Friday and reopens on Sunday, New York time.
library Weeks {
    uint256 internal constant WINTER = 1_795_824_000; // Sat 28 Nov 2026: EST, Friday's close Sat 01:00 UTC, Sunday's reopen Mon 01:00 UTC
    uint256 internal constant SUMMER = 1_784_937_600; // Sat 25 Jul 2026: EDT, Friday's close Sat 00:00 UTC, Sunday's reopen Mon 00:00 UTC
    uint256 internal constant FALL_BACK = 1_793_404_800; // Sat 31 Oct 2026: Friday's close in EDT, Sunday's reopen in EST, Mon 01:00 UTC
    uint256 internal constant SPRING_FORWARD = 1_804_896_000; // Sat 13 Mar 2027: Friday's close in EST, Sat 01:00 UTC; Sunday's reopen in EDT

    /// @notice solady's `DateTimeLib.weekday`, the independent model: 1 is Monday, 7 is Sunday.
    function weekday(uint256 t) internal pure returns (uint256) {
        return ((t / 86400 + 3) % 7) + 1;
    }

    /// @notice A-3 and A-4.3 in day-and-hour words: Saturday, Sunday, or Monday before 01:30 UTC.
    function inWindow(uint256 t) internal pure returns (bool) {
        uint256 d = weekday(t);
        return d == 6 || d == 7 || (d == 1 && t % 86400 < 1 hours + 30 minutes);
    }
}

/// @notice Two reopen-held records on one stock-shaped feed, the window on and off, both at the stocks' G and S, and the plain record beside them.
/// @dev A $700 row, an 18-decimal collateral, a 6-decimal quote; S 25h, G 12h, Base's grace.
abstract contract WindowRig is WarpClock {
    uint256 internal constant S = 25 hours; // the staleness: a stock row's 90,000 s
    uint256 internal constant G = 12 hours; // the hold trigger: a stock row's 43,200 s
    uint256 internal constant SEQ_GRACE = 3600;
    uint256 internal constant HOLD = 30 minutes;
    uint256 internal constant RELIGHT = 1 hours + 30 minutes; // the window's end, Monday 01:30 UTC, from Monday 00:00
    int256 internal constant PX = 700e8;

    MockERC20 internal usdc;
    MockERC20 internal stock;
    MockAggregator internal feed;
    MockSequencerFeed internal seq;
    ReopenHeldOracleRecord internal rec; // the window on: a stock row
    ReopenHeldOracleRecord internal off; // the window off: AERO's shape, at the same G and S
    HeldOracleRecord internal base;

    function setUp() public virtual {
        _warpTo(Weeks.SUMMER - 30 days); // before every week a test visits, so no test winds the clock back
        usdc = new MockERC20("USD Coin", "USDC", 6);
        stock = new MockERC20("Coinbase Stock", "STKc", 18);
        feed = new MockAggregator(8, PX);
        seq = new MockSequencerFeed();
        seq.setStatus(0, 1);
        rec = _new(G, true);
        off = _new(G, false);
        base = new HeldOracleRecord(address(feed), address(usdc), address(stock), S, address(seq), SEQ_GRACE);
        _warpBy(HOLD);
        feed.pushAnswer(PX); // a phase's first round reads dark until HOLD old, so the rig starts on its second
    }

    /// @dev A record at gap `gap`: the weekend-dark class when `weekendDark`, else the plain reopen-held one.
    function _new(uint256 gap, bool weekendDark) internal returns (ReopenHeldOracleRecord) {
        if (weekendDark) return new WeekendDarkOracleRecord(address(feed), address(usdc), address(stock), S, address(seq), SEQ_GRACE, gap);
        return new ReopenHeldOracleRecord(address(feed), address(usdc), address(stock), S, address(seq), SEQ_GRACE, gap);
    }

    /// @dev Bring the feed back at `t` after any silence: a print, held for HOLD, then a second whose gap is HOLD, so lit from `t + HOLD` on.
    function _resume(uint256 t) internal {
        _warpTo(t);
        feed.pushAnswer(PX);
        _warpBy(HOLD);
        feed.pushAnswer(PX);
    }

    function _min(HeldOracleRecord r) internal view returns (uint256) {
        return r.minPrice(address(usdc), address(stock));
    }

    /// @dev Print every ten minutes from now to `until`: a feed with no silence, so only the window can darken it.
    function _printTo(uint256 until) internal {
        while (_now() + 10 minutes <= until) {
            _warpBy(10 minutes);
            feed.pushAnswer(PX);
        }
    }

    /// @dev A 24/5 week: print every ten minutes from Friday to its last print, nothing through the weekend, then the reopen print.
    function _sessionWeek(uint256 sat, uint256 lastPrint, uint256 reopen) internal {
        _resume(sat - 1 days);
        _printTo(lastPrint - 10 minutes);
        _warpTo(lastPrint);
        feed.pushAnswer(PX);
        _warpTo(reopen);
        feed.pushAnswer(PX);
        assertGe(reopen, sat + 48 hours, "rig: the reopen is a Monday");
    }

    /// @dev Dark on every price read and credit shut on the window-on record.
    function _assertDark(string memory why) internal view {
        assertEq(_min(rec), 0, string.concat(why, ": minPrice"));
        assertEq(rec.lastObserved(address(usdc), address(stock)), 0, string.concat(why, ": lastObserved"));
        assertFalse(rec.persistedBelowDistress(address(usdc), address(stock), type(uint256).max), string.concat(why, ": distress"));
        assertFalse(rec.creditOpen(), string.concat(why, ": creditOpen"));
    }

    /// @dev Lit, at the plain record's price, credit open as the plain record's is.
    function _assertLit(string memory why) internal view {
        assertGt(_min(rec), 0, string.concat(why, ": lit"));
        assertEq(_min(rec), _min(base), string.concat(why, ": not the plain record's price"));
        assertEq(rec.creditOpen(), base.creditOpen(), string.concat(why, ": creditOpen"));
    }
}

/// @title ReopenHeldOracleRecordWindowTest
/// @notice A-3, A-4 and A-6: the weekend window, Saturday 00:00 to Monday 01:30 UTC, the weekend-dark class's; and the hold trigger G, apart from S.
contract ReopenHeldOracleRecordWindowTest is WindowRig {
    /* ============================== THE WINDOW ============================== */

    /// @notice The window's two edges to the second, on a feed that never goes quiet: Fri 23:59:59 lit, Sat 00:00 dark; Mon 01:29:59 dark, 01:30 lit.
    function test_Window_TheEdges_OnAFeedThatNeverStops() public {
        uint256 sat = Weeks.WINTER;
        _resume(sat - 1 days);
        _printTo(sat - 1);
        _warpTo(sat - 1);
        _assertLit("Fri 23:59:59");
        _warpTo(sat);
        _assertDark("Sat 00:00:00");
        assertGt(_min(base), 0, "premise: the feed prices at Saturday 00:00");
        _printTo(sat + 48 hours + RELIGHT - 1);
        _warpTo(sat + 48 hours + RELIGHT - 1);
        _assertDark("Mon 01:29:59");
        _warpTo(sat + 48 hours + RELIGHT);
        _assertLit("Mon 01:30:00");
    }

    /// @notice The plain reopen-held record has no window: AERO's shape lends through the weekend on a feed that prints through it.
    /// @notice Only the weekend-dark class answers `WEEKEND_DARK`; the plain record has no such getter.
    function test_Window_ThePlainRecordNeverDarkens() public {
        uint256 sat = Weeks.WINTER;
        _resume(sat - 1 days);
        for (uint256 t = sat - 1 hours; t < sat + 49 hours + 30 minutes; t += 1 hours) {
            _printTo(t);
            _warpTo(t);
            assertEq(_min(off), _min(base), string.concat("the window darkened the plain reopen-held record, at ", vm.toString(t)));
            assertGt(_min(off), 0, "premise: the feed prices");
        }
        (bool answers,) = address(off).staticcall(abi.encodeWithSignature("WEEKEND_DARK()"));
        assertFalse(answers, "the plain record answers WEEKEND_DARK");
        assertTrue(WeekendDarkOracleRecord(address(rec)).WEEKEND_DARK(), "the stock record does not answer WEEKEND_DARK");
    }

    /// @notice Summer: Friday's close at Sat 00:00, the reopen print at Mon 00:00 held to 00:30, the window to 01:30: lit at 01:30.
    function test_Window_SummerReopen_RelightsAt0130() public {
        _relightsAt0130(Weeks.SUMMER, Weeks.SUMMER - 5 minutes, Weeks.SUMMER + 48 hours, "summer");
    }

    /// @notice Winter: Friday's close at Sat 01:00, inside the window; the reopen print at Mon 01:00, held to 01:30, which is the window's end.
    function test_Window_WinterReopen_RelightsAt0130() public {
        _relightsAt0130(Weeks.WINTER, Weeks.WINTER + 55 minutes, Weeks.WINTER + 49 hours, "winter");
    }

    /// @notice The weekend New York leaves daylight time: Friday's close at Sat 00:00 UTC, Sunday's reopen at Mon 01:00 UTC; lit at 01:30.
    function test_Window_TheFallBackWeekend_RelightsAt0130() public {
        _relightsAt0130(Weeks.FALL_BACK, Weeks.FALL_BACK - 5 minutes, Weeks.FALL_BACK + 49 hours, "fall back");
    }

    /// @notice The weekend New York enters daylight time: Friday's close at Sat 01:00 UTC, Sunday's reopen at Mon 00:00 UTC; lit at 01:30.
    function test_Window_TheSpringForwardWeekend_RelightsAt0130() public {
        _relightsAt0130(Weeks.SPRING_FORWARD, Weeks.SPRING_FORWARD + 55 minutes, Weeks.SPRING_FORWARD + 48 hours, "spring forward");
    }

    function _relightsAt0130(uint256 sat, uint256 lastPrint, uint256 reopen, string memory season) internal {
        _sessionWeek(sat, lastPrint, reopen);
        uint256 lit = sat + 48 hours + RELIGHT;
        uint256[4] memory dark = [sat, sat + 24 hours, reopen, lit - 1];
        for (uint256 i; i < dark.length; ++i) {
            _warpTo(dark[i]);
            _assertDark(string.concat(season, ": inside the window at ", vm.toString(dark[i] - sat)));
        }
        _warpTo(lit);
        _assertLit(string.concat(season, ": Monday 01:30"));
    }

    /// @notice S-19 with the 01:30 end: a print inside the window does not light the winter reopen early; the window holds it to 01:30.
    function test_Window_APrintInsideTheWindow_TheWinterReopen_StillDarkTo0130() public {
        uint256 sat = Weeks.WINTER;
        _resume(sat - 1 days);
        _printTo(sat + 55 minutes);
        _warpTo(sat + 48 hours + 30 minutes);
        feed.pushAnswer(PX); // a correction printed Mon 00:30 UTC, half an hour before the winter reopen
        _warpTo(sat + 49 hours);
        feed.pushAnswer(PX); // the reopen, its gap under G, so no hold of its own
        _warpTo(sat + 49 hours + 20 minutes);
        _assertDark("the reopen's own gap is short, but the window still runs");
        _warpTo(sat + 48 hours + RELIGHT);
        _assertLit("Monday 01:30");
    }

    /// @notice FUZZ against solady's `weekday`, an independent model: the window-on record is dark exactly on Saturday, Sunday and Monday to 01:30.
    function testFuzz_Window_IsTheSecondsOfWeekModel(uint256 t) public {
        t = bound(t, _now() + 2 hours, _now() + 800 days);
        _warpTo(t - 1 hours);
        feed.pushAnswer(PX); // a round an hour old at `t`: fit, and standing since before any hold could begin
        _warpTo(t);
        assertGt(_min(base), 0, "premise: the plain record prices");
        bool dark = Weeks.inWindow(t);
        assertEq(_min(rec) == 0, dark, "the window is not Saturday, Sunday and Monday to 01:30 UTC");
        assertEq(rec.creditOpen(), !dark, "credit does not follow the window");
        assertEq(_min(off), _min(base), "the plain reopen-held record is not the plain held record's");
    }

    /// @notice S-21a: a weekend read is answered before the sequencer or the feed is called, for a few hundred gas; on a weekday the window costs a few
    /// hundred.
    function test_Window_AWeekendReadCallsNoFeed_AndTheWindowCostsAFewHundredGas() public {
        uint256 sat = Weeks.WINTER;
        _resume(sat - 1 days);
        _printTo(sat - 1 hours);
        _warpTo(sat - 30 minutes);
        _gasOf(rec); // warm every account and slot both reads touch, so the two are measured alike
        _gasOf(off);
        uint256 on = _gasOf(rec);
        uint256 plain = _gasOf(off);
        assertLe(on, plain + 300, "the window check costs more than a few hundred gas on a weekday");
        _warpTo(sat + 12 hours);
        vm.expectCall(address(feed), abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector), 0);
        vm.expectCall(address(seq), abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector), 0);
        uint256 weekend = _gasOf(rec);
        assertLe(weekend, 3000, "a weekend read costs more than an answer with no call");
    }

    function _gasOf(HeldOracleRecord r) internal view returns (uint256 used) {
        uint256 g = gasleft();
        r.minPrice(address(usdc), address(stock));
        used = g - gasleft();
    }

    /* ============================== THE HOLD TRIGGER G ============================== */

    /// @notice A-4.2: a silence over G and under S stays lit through the silence at the standing round, and its first print is held for HOLD.
    function test_ReopenHold_ASilenceOverGUnderS_IsLitThenHeld() public {
        _resume(Weeks.WINTER - 5 days + 6 hours); // a Monday morning, clear of the window
        uint256 last = _now();
        _warpTo(last + G + 1 hours);
        assertEq(_min(rec), _min(off), "premise: the window plays no part on a weekday");
        _assertLit("a silence over G, under S: lit at the standing round");
        uint256 t0 = last + G + 1 hours + 10 minutes;
        _warpTo(t0);
        feed.pushAnswer(PX * 103 / 100);
        _assertDark("the first print after a silence over G");
        _warpTo(t0 + HOLD - 1);
        _assertDark("a second short of the hold");
        _warpTo(t0 + HOLD);
        _assertLit("the hold's end");
    }

    /// @notice A silence under G - HOLD never holds its first print: G, not S, is the trigger, and the two are apart.
    function test_ReopenHold_ASilenceUnderGMinusHold_NeverHolds() public {
        _resume(Weeks.WINTER - 5 days + 6 hours);
        _warpBy(G - HOLD - 1);
        feed.pushAnswer(PX);
        _assertLit("the first print after a silence under G - HOLD");
    }

    /// @notice The constructor requires HOLD < G <= S, and reads both new fields back through their getters.
    function test_ReopenHold_TheGapTriggerRail() public {
        bytes4 bad = HeldOracleRecord.BadParams.selector;
        vm.expectRevert(bad);
        _new(HOLD, true);
        vm.expectRevert(bad);
        _new(S + 1, true);
        vm.expectRevert(bad);
        _new(0, false);
        assertEq(_new(HOLD + 1, true).HOLD_GAP(), HOLD + 1, "a G a second over the hold refuses");
        assertEq(_new(S, false).HOLD_GAP(), S, "a G at the staleness refuses: AERO's shape");
        assertEq(rec.HOLD_GAP(), G, "the getter misreads G");
        assertEq(rec.MAX_STALENESS(), S, "the getter misreads S");
    }

    /// @notice FUZZ, THE RULING AS THE MODEL: never lit on [t0, t0 + HOLD) after a print whose gap exceeds G, nor in the window; lit only as the plain record.
    function testFuzz_ReopenHold_NeverLitInsideHoldAfterAGapOverG(uint256 seed, uint8 count) public {
        _replay(seed, count, _checkRuling);
    }

    /// @notice FUZZ: outside a hold and outside the window every read, the settle twin's included, is the plain record's.
    function testFuzz_OutsideAHoldAndTheWindow_EveryReadIsHeldOracleRecords(uint256 seed, uint8 count) public {
        _replay(seed, count, _checkOutside);
    }

    function _ruledHeld(uint256[] memory at, uint256 m, uint256 c) internal pure returns (bool) {
        for (uint256 k = 1; k <= m; ++k) {
            if (at[k] <= c && c < at[k] + HOLD && at[k] - at[k - 1] > G) return true;
        }
        return false;
    }

    function _checkRuling(uint256[] memory at, uint256 m) internal view {
        uint256 p = _min(rec);
        if (_ruledHeld(at, m, _now()) || Weeks.inWindow(_now())) {
            assertEq(p, 0, "lit inside a hold or the window");
            assertFalse(rec.creditOpen(), "credit open inside a hold or the window");
        }
        if (p != 0) assertEq(p, _min(base), "lit where the plain record is not, or at another price");
        if (rec.creditOpen()) assertGt(p, 0, "credit open on a dark price");
    }

    function _checkOutside(uint256[] memory at, uint256 m) internal view {
        uint256 c = _now();
        if (Weeks.inWindow(c)) return;
        for (uint256 k = 1; k <= m; ++k) {
            if (at[k] + HOLD > c && at[k] - at[k - 1] > G - HOLD) return; // a hold, or the partial one a silence just under G buys
        }
        (address q, address k2) = (address(usdc), address(stock));
        uint256 p = _min(base);
        assertEq(_min(rec), p, "outside: minPrice");
        assertEq(rec.persistedBelowDistress(q, k2, p + 1), base.persistedBelowDistress(q, k2, p + 1), "outside: distress");
        assertEq(rec.persistedBelowSettle(q, k2, p + 1), base.persistedBelowSettle(q, k2, p + 1), "outside: settle");
        assertEq(rec.creditOpen(), base.creditOpen(), "outside: creditOpen");
    }

    /// @dev The stamp gap before round `i`: busy, around G, just past it, around S, or a closure.
    function _gap(uint256 seed, uint256 i) internal pure returns (uint256) {
        uint256 h = uint256(keccak256(abi.encode(seed, i, "gap")));
        uint256 v = h >> 8;
        uint256 kind = h % 5;
        if (kind == 0) return v % 20 minutes;
        if (kind == 1) return G - 3 * HOLD + v % (4 * HOLD + 1);
        if (kind == 2) return G + 1 + v % HOLD;
        if (kind == 3) return S - 3 * HOLD + v % (4 * HOLD + 1);
        return S + HOLD + v % (2 * S);
    }

    /// @dev Lay a fuzzed history from a fuzzed second of the week, the feed resumed there, and check twice between each print and the next.
    function _replay(uint256 seed, uint8 count, function(uint256[] memory, uint256) internal view check) internal {
        _resume(_now() + 1 days + uint256(keccak256(abi.encode(seed, "start"))) % 7 days);
        uint256 n = 2 + uint256(count) % 23;
        uint256[] memory at = new uint256[](n + 1);
        at[0] = _now();
        for (uint256 i = 1; i <= n; ++i) {
            at[i] = at[i - 1] + _gap(seed, i);
        }
        for (uint256 i = 1; i <= n; ++i) {
            _warpTo(at[i]);
            feed.pushAnswer(int256(uint256(PX) / 2 + uint256(keccak256(abi.encode(seed, i, "px"))) % uint256(PX)));
            uint256 span = i < n ? at[i + 1] - at[i] : S + HOLD;
            if (span == 0) continue;
            uint256 h = uint256(keccak256(abi.encode(seed, i, "at")));
            uint256 c1 = at[i] + (h % 3 == 0 ? Math.min(HOLD - 1, span - 1) : (h >> 8) % span);
            _warpTo(c1);
            check(at, i);
            _warpTo(c1 + (h >> 128) % (at[i] + span - c1));
            check(at, i);
        }
    }
}

/// @notice The stocks vault's shape on a weekend-dark record, on plain banded terms with no expiry band, so a loan can be made to expire inside the window.
/// @dev One $700 row, buffer 4000, k 1.25, a 7 to 30 day rail; the rig loan is 3,000 USDC on 10 tokens, its trigger at $375.
abstract contract WindowVaultRig is WarpClock {
    uint256 internal constant S = 25 hours;
    uint256 internal constant G = 12 hours;
    uint256 internal constant SEQ_GRACE = 3600;
    uint256 internal constant HOLD = 30 minutes;
    uint256 internal constant RELIGHT = 1 hours + 30 minutes;
    uint256 internal constant Q96 = 1 << 96;
    uint256 internal constant UNITS = 10e18;
    uint256 internal constant PRINCIPAL = 3000e6;
    uint256 internal constant OPEN_USD8 = 700e8;
    uint64 internal constant MIN_T = 7 days;
    uint64 internal constant MAX_T = 30 days;

    Ace internal ace;
    AceReader internal read;
    MockERC20 internal usdc;
    MockERC20 internal stock;
    MockAggregator internal feed;
    MockSequencerFeed internal seq;
    ReopenHeldOracleRecord internal rec;
    AceVault internal vault;
    BandedCuratorTerms internal bt;

    address internal curator = address(0x2506);
    address internal alice = address(0xA11CE);
    address internal borrower = address(0xB0BA);
    address internal lender = address(0x1E4D);

    function setUp() public {
        _warpTo(Weeks.SUMMER - 30 days);
        usdc = new MockERC20("USD Coin", "USDC", 6);
        stock = new MockERC20("Coinbase Stock", "STKc", 18);
        (ace,) = AceFixtures.newAceWithEscrow(AceFixtures.TREASURY);
        read = new AceReader(address(ace));
        feed = new MockAggregator(8, int256(OPEN_USD8));
        seq = new MockSequencerFeed();
        seq.setStatus(0, 1);
        rec = new WeekendDarkOracleRecord(address(feed), address(usdc), address(stock), S, address(seq), SEQ_GRACE, G);
        _warpBy(HOLD);
        _print(OPEN_USD8);
        _deployVault();
        usdc.mint(alice, 50_000e6);
        vm.startPrank(alice);
        usdc.approve(address(vault), 50_000e6);
        vault.deposit(50_000e6, alice);
        vm.stopPrank();
    }

    function _cfg() internal view returns (VaultConfig memory) {
        return
            VaultConfig({ace: address(ace), asset: address(usdc), curator: curator, guardian: address(0xB6BE), perfFeeBps: 1000, vestWindow: 7 days, seed: 1e6});
    }

    function _deployVault() internal {
        address predicted = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        Listing[] memory l = new Listing[](1);
        l[0] = Listing({collateral: address(stock), row: Row({record: address(rec), bufferBps: 4000, lenderAprBps: 1200, minTenor: MIN_T, maxTenor: MAX_T})});
        CuratorTermsConfig memory c = CuratorTermsConfig({
            vault: predicted,
            ace: address(ace),
            asset: address(usdc),
            settings: address(0),
            minPrincipal: 10e6,
            coverageWad: 1.25e18,
            timelock: 3 days,
            minTenor: MIN_T,
            maxTenor: MAX_T,
            door: true,
            inKind: false
        });
        bt = new BandedCuratorTerms(c, l, BandedVaults.ruled());
        VaultSeed.fund(_cfg(), predicted);
        ProductConfig memory pc = ProductConfig({terms: address(bt), drainable: true, capTimelock: 1 days, minTenor: MIN_T, maxTenor: MAX_T});
        CapListing[] memory caps = new CapListing[](2);
        caps[0] = CapListing(address(stock), 20_000e6);
        caps[1] = CapListing(predicted, 20_000e6);
        vault = new AceVault(_cfg(), pc, caps, "40A-TERM-STOCKS-USDC", "40A-TERM-STOCKS-USDC");
        require(address(vault) == predicted, "rig: the vault landed off its predicted address");
    }

    function _px(uint256 usd8) internal pure returns (uint256) {
        return FullMath.mulDiv(usd8, Q96 * 1e6, 1e8 * 1e18);
    }

    function _print(uint256 usd8) internal {
        feed.pushAnswer(int256(usd8));
    }

    function _min() internal view returns (uint256) {
        return rec.minPrice(address(usdc), address(stock));
    }

    /// @dev Keep the feed printing every three hours until `until`.
    function _printUntil(uint256 until, uint256 usd8) internal {
        while (_now() + 3 hours <= until) {
            _warpBy(3 hours);
            _print(usd8);
        }
    }

    /// @dev Bring the feed back at `t` after any silence: a print, held for HOLD, then a second whose gap is HOLD, so lit from `t + HOLD` on.
    function _resumeAt(uint256 t) internal {
        _warpTo(t);
        _print(OPEN_USD8);
        _warpBy(HOLD);
        _print(OPEN_USD8);
    }

    /// @dev The rig loan at `tenor`.
    function _loan(uint64 tenor) internal returns (uint256 loanId) {
        stock.mint(borrower, UNITS);
        vm.startPrank(borrower);
        stock.approve(address(vault), UNITS);
        loanId = vault.borrow(
            BorrowRequest({collateral: address(stock), units: UNITS, principal: PRINCIPAL, tenor: tenor, minPayout: 0, minBufferWad: 0, deadline: 0}), "", ""
        );
        vm.stopPrank();
    }
}

/// @title ReopenHeldOracleRecordWindowVaultTest
/// @notice What the window does to settling: the take waits for the relight, band on or off, and the settle twin is not gated.
contract ReopenHeldOracleRecordWindowVaultTest is WindowVaultRig {
    /// @notice S-21c: a loan distressed at Friday's close reads settleable on the settle twin in the window, but band-on `finalize` refuses until the relight.
    function test_Window_TheSettleTwinIsNotGated_BandOnFinalizeRefuses() public {
        uint256 sat = Weeks.WINTER;
        _resumeAt(sat - 3 days);
        uint256 loanId = _loan(0);
        uint256 trig = read.triggerPrice(loanId);
        _printUntil(sat - 2 hours, OPEN_USD8);
        _warpTo(sat - 1 hours);
        _print(350e8);
        _warpTo(sat + 10 minutes);
        assertTrue(rec.persistedBelowSettle(address(usdc), address(stock), trig), "the settle twin is gated in the window");
        assertEq(_min(), 0, "premise: dark in the window");
        vm.expectRevert(NoRecordPrice.selector);
        ace.finalize(loanId);
        _warpTo(sat + 49 hours);
        _print(340e8);
        _warpTo(sat + 48 hours + RELIGHT - 1);
        vm.expectRevert(NoRecordPrice.selector);
        ace.finalize(loanId);
        _warpTo(sat + 48 hours + RELIGHT);
        Loan memory l = read.loan(loanId);
        ace.finalize(loanId);
        uint256 take = Math.min(FullMath.mulDivRoundingUp(l.debt, Q96, _px(340e8)), l.collateralUnits);
        assertEq(read.invPotOf(ace.loanMarket(loanId), loanId), take, "the relit take is not the debt at the reopen price");
    }

    /// @notice A BAND-OFF market naming this record refuses to settle in the window and settles at the relight: every recorded take reads `minPrice`.
    function test_Window_ABandOffMarketRefusesInTheWindow_SettlesAtTheRelight() public {
        uint256 sat = Weeks.WINTER;
        _resumeAt(sat - 3 days);
        MarketParams memory p = AceFixtures.marketParams(address(usdc), address(stock));
        (p.record, p.lender, p.price) = (address(rec), lender, _px(420e8));
        assertEq(p.deleverageBandBps, 0, "premise: band off");
        bytes32 id = ace.createMarket(p);
        usdc.mint(lender, 5000e6);
        vm.startPrank(lender);
        usdc.approve(address(ace), 5000e6);
        ace.deposit(id, 5000e6);
        vm.stopPrank();
        stock.mint(borrower, UNITS);
        vm.startPrank(borrower);
        stock.approve(ace.POSITION_MANAGER(), UNITS);
        uint256 loanId = ace.open(id, UNITS, 2000e6, p.minTenor, borrower, OpenBounds(0, 0, 0));
        vm.stopPrank();
        uint256 trig = read.triggerPrice(loanId);
        _printUntil(sat - 2 hours, OPEN_USD8);
        _warpTo(sat - 1 hours);
        _print(FullMath.mulDiv(trig * 9 / 10, 1e8 * 1e18, Q96 * 1e6));
        _warpTo(sat + 10 minutes);
        assertEq(_min(), 0, "premise: dark in the window");
        vm.expectRevert(NoRecordPrice.selector);
        ace.finalize(loanId);
        _warpTo(sat + 49 hours);
        _print(FullMath.mulDiv(trig * 9 / 10, 1e8 * 1e18, Q96 * 1e6));
        _warpTo(sat + 48 hours + RELIGHT - 1);
        vm.expectRevert(NoRecordPrice.selector);
        ace.finalize(loanId);
        _warpTo(sat + 48 hours + RELIGHT);
        ace.finalize(loanId);
        assertTrue(read.loan(loanId).closedAt != 0, "a band-off market did not settle at the relight");
    }

    /// @notice A loan expiring in the window, winter timing: `forceClose` refuses through it, then takes at the record at Monday 01:30.
    function test_Window_AWeekendExpiry_ForceClosesAtTheRelight_Winter() public {
        _weekendExpiry(Weeks.WINTER, Weeks.WINTER + 55 minutes, Weeks.WINTER + 49 hours);
    }

    /// @notice The same in summer: the reopen print at Monday 00:00 and its hold are over by 00:30, and the window holds the take to 01:30.
    function test_Window_AWeekendExpiry_ForceClosesAtTheRelight_Summer() public {
        _weekendExpiry(Weeks.SUMMER, Weeks.SUMMER - 5 minutes, Weeks.SUMMER + 48 hours);
    }

    function _weekendExpiry(uint256 sat, uint256 lastPrint, uint256 reopen) internal {
        _resumeAt(sat - 8 days - 12 hours - HOLD);
        uint256 loanId = _loan(9 days);
        uint64 x = read.loan(loanId).expiry;
        assertTrue(Weeks.inWindow(x), "premise: the loan expires inside the window");
        _printUntil(lastPrint - 1 hours, OPEN_USD8);
        _warpTo(lastPrint);
        _print(OPEN_USD8);
        _warpTo(x);
        vm.expectRevert(NoRecordPrice.selector);
        ace.forceClose(loanId);
        _warpTo(reopen);
        _print(400e8);
        _warpTo(sat + 48 hours + RELIGHT - 1);
        vm.expectRevert(NoRecordPrice.selector);
        ace.forceClose(loanId);
        _warpTo(sat + 48 hours + RELIGHT);
        uint256 d = read.loan(loanId).debt;
        ace.forceClose(loanId);
        assertEq(read.invPotOf(ace.loanMarket(loanId), loanId), FullMath.mulDivRoundingUp(d, Q96, _px(400e8)), "the relit take is not the claim at the record");
    }

    /// @notice S-17's known residual: a Friday expiry left unsettled before a Monday holiday stays dark past `SETTLE_DARK_GRACE` and takes the need.
    /// @dev Summer timing, no Monday reopen: the window ends Mon 01:30, the record is stale, and it relights only after Tuesday's reopen and its hold.
    function test_Window_AFridayExpiryUnsettledBeforeAMondayHoliday_TakesTheNeedAtTheGrace() public {
        uint256 sat = Weeks.SUMMER;
        _resumeAt(sat - 7 days - 5 hours - HOLD);
        uint256 loanId = _loan(0);
        uint64 x = read.loan(loanId).expiry;
        assertEq(x, sat - 5 hours, "premise: the loan expires Friday 19:00 UTC");
        _printUntil(sat - 10 minutes, OPEN_USD8);
        _warpTo(uint256(x) + Constants.SETTLE_DARK_GRACE - 1);
        assertEq(_min(), 0, "premise: dark on the holiday Monday");
        vm.expectRevert(NoRecordPrice.selector);
        ace.forceClose(loanId);
        _warpTo(uint256(x) + Constants.SETTLE_DARK_GRACE);
        Loan memory l = read.loan(loanId);
        uint256 need = FullMath.mulDivRoundingUp(l.debt, Q96, ace.idToMarketParams(l.market).price);
        ace.forceClose(loanId);
        assertEq(read.invPotOf(ace.loanMarket(loanId), loanId), need, "past the grace the dark take is not the need");
    }
}
