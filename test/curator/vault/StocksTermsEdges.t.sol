// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import {InsufficientCash} from "../../../src/ace/hub/Borrower.sol";
import {Loan, MarketParams, MigrateArgs, OpenBounds} from "../../../src/ace/hub/Types.sol";
import {Terms} from "../../../src/vault/libraries/AceVaultFlows.sol";
import {Row} from "../../../src/vault/curated/CuratorTerms.sol";
import {StocksCuratorTerms} from "../../../src/vault/curated/StocksCuratorTerms.sol";
import {TenorSetRig} from "./TenorSetRig.sol";

/// @title StocksTermsEdgesTest
/// @notice The stocks terms' rules to the second: the set at every edge and site, a week on the rail and the row, the top-up floor where its arms meet.
/// @notice The band to the second in a winter and a summer week, the holder's own hub refinance into it, and the consent to a term ending now or before.
/// @dev Every expectation is written out by hand from the ruling, never derived from the terms' own constants.
contract StocksTermsEdgesTest is TenorSetRig {
    uint256 internal constant SAT_SUMMER = 1_816_387_200; // Sat 24 Jul 2027 00:00 UTC, New York on daylight time

    /* ============================== THE SET, AT EVERY EDGE ============================== */

    /// @notice Each second edge of the set at the predicate, the open's answer and the extension's consent: only 60, 3599 and the four weeks are yes.
    function test_A5_TheSetAtEverySecondEdge_PredicateOpenAndConsent() public {
        uint256[16] memory t = [
            uint256(59),
            60,
            3599,
            3600,
            7 days - 1,
            7 days,
            7 days + 1,
            14 days - 1,
            14 days,
            14 days + 1,
            21 days - 1,
            21 days,
            21 days + 1,
            28 days - 1,
            28 days,
            28 days + 1
        ];
        bool[16] memory yes = [false, true, true, false, false, true, false, false, true, false, false, true, false, false, true, false];
        uint256 id = _borrow(vault, 7 days);
        for (uint256 i; i < t.length; ++i) {
            string memory at = vm.toString(t[i]);
            assertEq(bt.tenorAllowed(t[i]), yes[i], string.concat("the predicate at ", at));
            try bt.borrowTerms(borrower, _request(uint64(t[i])), "") returns (MarketParams memory, Terms memory got) {
                assertTrue(yes[i], string.concat("an open off the set was answered at ", at));
                assertEq(got.tenor, t[i], string.concat("the open's tenor is not the one asked at ", at));
            } catch (bytes memory err) {
                assertFalse(yes[i], string.concat("an open on the set was refused at ", at));
                assertEq(bytes4(err), StocksCuratorTerms.TenorNotInSet.selector, string.concat("an off-set open refused by another name at ", at));
            }
            assertEq(bt.admitsExtension(_ext(id, uint64(_now() + t[i])), ""), yes[i], string.concat("the consent at ", at));
        }
    }

    /// @notice The after-lend site at every in-rail off-set edge: a vault refinance at 3600 s or a week's multiple plus or less a second refuses there.
    /// @notice The same refinance at 28 days lands.
    function test_A5_TheSetAfterTheLend_AtEveryInRailEdge() public {
        uint256 id = _borrow(vault, 7 days);
        uint256 debt = ace.debtOf(id) + 100e6; // the successor's principal clears the old debt and its own fee
        uint64[8] memory off = [uint64(3600), 7 days - 1, 7 days + 1, 14 days - 1, 14 days + 1, 21 days - 1, 21 days + 1, 28 days - 1];
        for (uint256 i; i < off.length; ++i) {
            vm.prank(borrower);
            vm.expectRevert(StocksCuratorTerms.TenorNotInSet.selector);
            vault.refinanceFor(id, address(stock), debt, off[i], 0, 0, 0, 0, address(0), "");
        }
        vm.prank(borrower);
        (uint256 newId,) = vault.refinanceFor(id, address(stock), debt, 28 days, 0, 0, 0, 0, address(0), "");
        assertEq(read.loan(newId).tenor, 28 days, "CONTROL: the 28-day refinance did not land");
    }

    /* ============================== A WEEK ON THE RAIL AND THE ROW ============================== */

    /// @notice The rail and the row each hold a week to the second: ending at 7 days - 1 or starting at 7 days + 1 refuses, ending or starting at 7 days lands.
    function test_A5_AWeekOnTheRailAndTheRow_ToTheSecond() public {
        bytes4 off = StocksCuratorTerms.WeekOffRail.selector;
        vm.expectRevert(off);
        _stocksTerms(address(0xBEEF), 60, 7 days - 1, 0, 0);
        vm.expectRevert(off);
        _stocksTerms(address(0xBEEF), 7 days + 1, 28 days, 0, 0);
        assertEq(_stocksTerms(address(0xBEEF), 60, 7 days, 0, 0).MAX_TENOR(), 7 days, "CONTROL: a rail ending at a week did not deploy");
        assertEq(_stocksTerms(address(0xBEEF), 7 days, 28 days, 0, 0).MIN_TENOR(), 7 days, "CONTROL: a rail starting at a week did not deploy");
        vm.expectRevert(off);
        _stocksTerms(address(0xBEEF), 60, 28 days, 60, 7 days - 1);
        vm.expectRevert(off);
        _stocksTerms(address(0xBEEF), 60, 28 days, 7 days + 1, 28 days);
        address curator = vault.CURATOR();
        vm.prank(curator);
        vm.expectRevert(off);
        bt.submitCollateral(address(stock), _row(60, 7 days - 1));
        vm.prank(curator);
        vm.expectRevert(off);
        bt.submitCollateral(address(stock), _row(7 days + 1, 28 days));
        vm.prank(curator);
        bt.submitCollateral(address(stock), _row(60, 7 days));
        (Row memory pending,) = bt.pendingRowOf(address(stock));
        assertEq(pending.maxTenor, 7 days, "CONTROL: a row ending at a week was not submitted");
    }

    /* ============================== THE TOP-UP FLOOR WHERE ITS ARMS MEET ============================== */

    /// @notice S-23(c) at a week's tenor, where tenor and cap are one: the top-up lands in the opening block and refuses a second later; 59m59s likewise.
    /// @notice A 28-day loan tops up with 21 days left and with exactly a week left, and not a second less: the cap, not its tenor, is the floor.
    function test_A5_TheTopUpFloor_WhereItsArmsMeet() public {
        uint64[2] memory whole = [uint64(7 days), 3599];
        for (uint256 i; i < whole.length; ++i) {
            uint256 id = _borrow(vault, whole[i]);
            uint256 d0 = read.loan(id).debt;
            vm.prank(borrower);
            vault.drawMoreFor(id, 100e6, 0, 0, 0, "");
            assertEq(read.loan(id).debt, d0 + 100e6, string.concat("CONTROL: the opening-block top-up did not land at ", vm.toString(whole[i])));
            _warpBy(1);
            vm.prank(borrower);
            vm.expectRevert(StocksCuratorTerms.TermLeftTooShort.selector);
            vault.drawMoreFor(id, 100e6, 0, 0, 0, "");
        }
        uint256 long = _borrow(vault, 28 days);
        uint64 x = read.loan(long).expiry;
        _at(x - 21 days);
        vm.prank(borrower);
        vault.drawMoreFor(long, 100e6, 0, 0, 0, "");
        _at(x - 7 days);
        vm.prank(borrower);
        vault.drawMoreFor(long, 100e6, 0, 0, 0, "");
        assertEq(read.loan(long).expiry, x, "CONTROL: the top-ups moved the expiry");
        _warpBy(1);
        vm.prank(borrower);
        vm.expectRevert(StocksCuratorTerms.TermLeftTooShort.selector);
        vault.drawMoreFor(long, 100e6, 0, 0, 0, "");
    }

    /* ============================== THE BAND IN BOTH SEASONS ============================== */

    /// @notice The band to the second in a winter week and a summer one: Fri 19:59:59 out, 20:00 in, Mon 01:59:59 in, 02:00 out, UTC in either.
    function test_A4_TheBand_ToTheSecond_WinterAndSummer() public view {
        uint256[2] memory sats = [SAT, SAT_SUMMER];
        string[2] memory season = [string("winter"), "summer"];
        for (uint256 i; i < 2; ++i) {
            uint256 s = sats[i];
            assertEq(((s / 1 days + 3) % 7) + 1, 6, string.concat("premise: the ", season[i], " anchor is a Saturday"));
            assertEq(s % 1 days, 0, string.concat("premise: the ", season[i], " anchor is midnight"));
            assertFalse(bt.weekendExpiry(s - 4 hours - 1), string.concat(season[i], ": Fri 19:59:59 is in the band"));
            assertTrue(bt.weekendExpiry(s - 4 hours), string.concat(season[i], ": Fri 20:00:00 is out of the band"));
            assertTrue(bt.weekendExpiry(s + 24 hours), string.concat(season[i], ": Sun 00:00:00 is out of the band"));
            assertTrue(bt.weekendExpiry(s + 50 hours - 1), string.concat(season[i], ": Mon 01:59:59 is out of the band"));
            assertFalse(bt.weekendExpiry(s + 50 hours), string.concat(season[i], ": Mon 02:00:00 is in the band"));
            assertFalse(bt.weekendExpiry(s - 1 days - 4 hours), string.concat(season[i], ": Thu 20:00:00 is in the band"));
        }
    }

    /// @notice A summer week through the vault at the shortest tenor: a minute's open to expire Fri 19:59:59 lands, a second later it refuses.
    /// @notice On Monday one to expire at 01:59:59 refuses, and one to expire at 02:00:00 lands.
    function test_A4_AMinutesOpenAtTheSummerBandEdges() public {
        uint256 fri20 = SAT_SUMMER - 4 hours;
        uint256 mon02 = SAT_SUMMER + 50 hours;
        _at(fri20 - 61);
        uint256 id = _borrow(vault, 60);
        assertEq(read.loan(id).expiry, fri20 - 1, "premise: the minute's loan expires Fri 19:59:59");
        uint256 debt = ace.debtOf(id);
        vm.prank(borrower);
        ace.repay(id, debt);
        _warpBy(1);
        vm.prank(borrower);
        vm.expectRevert(StocksCuratorTerms.WeekendExpiry.selector);
        vault.borrow(_request(60), "", "");
        _at(mon02 - 61);
        vm.prank(borrower);
        vm.expectRevert(StocksCuratorTerms.WeekendExpiry.selector);
        vault.borrow(_request(60), "", "");
        _warpBy(1);
        id = _borrow(vault, 60);
        assertEq(read.loan(id).expiry, mon02, "the minute's loan to expire Mon 02:00:00 did not land");
    }

    /* ============================== THE HOLDER'S OWN HUB REFINANCE ============================== */

    /// @notice S-25's other half: the holder's own hub refinance at a set tenor, reusing the claim, is judged on its expiry in the consent, to the second.
    /// @notice From Fri 19:00:59 a 59-minute reuse, expiring 19:59:59, lands. From 19:01:00, expiring 20:00:00, it is refused and moves nothing.
    /// @notice Refused, the reuse draws cash a vault market never holds. A week's reuse from Fri 20:30 is refused the same way.
    function test_A4_ADirectHubClaimReuseIntoTheBand_IsRefused() public {
        _at(FRI_20 - 2 hours);
        uint256 id = _borrow(vault, 14 days);
        _at(FRI_20 - 1 hours + 59);
        uint256 snap = vm.snapshotState();
        Loan memory before = read.loan(id);
        MigrateArgs memory m = MigrateArgs(id, before.market, before.debt, 59 minutes, OpenBounds(0, 0, 0), 0, address(0));
        vm.prank(borrower);
        uint256 newId = ace.refinanceTo(m);
        assertEq(read.loan(newId).expiry, FRI_20 - 1, "CONTROL: the reuse expiring a second before the band did not land");
        vm.revertToState(snap);
        _warpBy(1);
        assertEq(_now() + 59 minutes, FRI_20, "premise: the reuse would expire as the band opens");
        vm.prank(borrower);
        vm.expectRevert(InsufficientCash.selector);
        ace.refinanceTo(m);
        assertEq(abi.encode(read.loan(id)), abi.encode(before), "a refused reuse into the band moved the loan");
        _at(FRI_20 + 30 minutes);
        m.newTenor = 7 days;
        vm.prank(borrower);
        vm.expectRevert(InsufficientCash.selector);
        ace.refinanceTo(m);
        assertEq(abi.encode(read.loan(id)), abi.encode(before), "a refused week's reuse into the band moved the loan");
    }

    /* ============================== A TERM ENDING NOW OR BEFORE ============================== */

    /// @notice The consent to a new expiry at or before now is a plain no, never a revert; a minute's term from now is a yes.
    function test_A5_TheConsentToATermEndingNowOrBefore_IsNo() public {
        uint256 id = _borrow(vault, 7 days);
        assertFalse(bt.admitsExtension(_ext(id, uint64(_now())), ""), "a term ending now was consented to");
        assertFalse(bt.admitsExtension(_ext(id, uint64(_now() - 1)), ""), "a term that ended a second ago was consented to");
        assertTrue(bt.admitsExtension(_ext(id, uint64(_now() + 60)), ""), "CONTROL: a minute's term was refused");
    }
}
