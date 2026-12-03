// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import {console2} from "forge-std/Test.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {NoInventoryAsk, NoRecordPrice} from "../../../src/ace/hub/Ace.sol";
import {ExtensionTooEarly, InsufficientCash} from "../../../src/ace/hub/Borrower.sol";
import {MarketInit} from "../../../src/ace/hub/MarketInit.sol";
import {LoanMath} from "../../../src/ace/hub/libraries/LoanMath.sol";
import {Loan, MarketParams, MigrateArgs, OpenBounds} from "../../../src/ace/hub/Types.sol";
import {BorrowRequest, Terms} from "../../../src/vault/libraries/AceVaultFlows.sol";
import {Row} from "../../../src/vault/curated/CuratorTerms.sol";
import {StocksCuratorTerms} from "../../../src/vault/curated/StocksCuratorTerms.sol";
import {TenorSetRig} from "./TenorSetRig.sol";

/// @title StocksTermsTenorSetTest
/// @notice A-5: the stocks terms admit a minute to under an hour, or 7, 14, 21 or 28 days, at open, on any extension, after every lend.
/// @notice A request naming no tenor takes a week, a top-up leaves the lesser of its tenor and a week, and AERO's plain banded terms move nothing.
/// @notice Beside them, the lending review's A-5 rows (S-23 to S-31) as the rule leaves them: the blackout, the hold, the grace, the ask, the collect.
contract StocksTermsTenorSetTest is TenorSetRig {
    uint256 internal constant Q96 = 1 << 96;

    /* ============================== THE SET (S-25) ============================== */

    /// @notice The class, and the predicate at each edge: 59 s and an hour refuse, 60 s and 59m59s land, whole weeks to four, nothing else.
    function test_A5_TheClassAndThePredicateAtItsEdges() public {
        assertTrue(bt.WEEKDAY_EXPIRY(), "the stocks terms do not read as their class");
        (bool answered,) = address(aeroTerms).call(abi.encodeCall(StocksCuratorTerms.tenorAllowed, (7 days)));
        assertFalse(answered, "the plain banded terms answer a tenor set");
        uint256[13] memory t = [uint256(0), 59, 60, 3599, 3600, 1 days, 7 days - 1, 7 days, 8 days, 14 days, 21 days, 28 days, 35 days];
        bool[13] memory yes = [false, false, true, true, false, false, false, true, false, true, true, true, false];
        for (uint256 i; i < t.length; ++i) {
            assertEq(bt.tenorAllowed(t[i]), yes[i], string.concat("the stocks set at ", vm.toString(t[i])));
        }
    }

    /// @notice FUZZ: the set is the rule at the predicate, at open and on an extension's new term, for any tenor to 40 days.
    function testFuzz_A5_TheSetIsTheRule(uint256 tenor) public {
        tenor = bound(tenor, 1, 40 days);
        bool ok = _inSet(tenor);
        assertEq(bt.tenorAllowed(tenor), ok, "the predicate is not the set");
        try bt.borrowTerms(borrower, _request(uint64(tenor)), "") returns (MarketParams memory, Terms memory t) {
            assertTrue(ok, "an open off the set was answered");
            assertEq(t.tenor, tenor, "the open's tenor is not the one asked");
        } catch (bytes memory err) {
            assertFalse(ok, "an open on the set was refused");
            assertEq(bytes4(err), StocksCuratorTerms.TenorNotInSet.selector, "an open off the set refused by another name");
        }
        uint256 id = _borrow(vault, 7 days);
        assertEq(bt.admitsExtension(_ext(id, uint64(_now() + tenor)), ""), ok, "the consent to a new term is not the set");
    }

    /// @notice An open off the set refuses through the vault too, and every set tenor opens there, its term the one asked.
    function test_A5_TheSetAtOpenThroughTheVault() public {
        uint64[3] memory off = [uint64(59), 3600, 10 days];
        for (uint256 i; i < off.length; ++i) {
            vm.prank(borrower);
            vm.expectRevert(StocksCuratorTerms.TenorNotInSet.selector);
            vault.borrow(_request(off[i]), "", "");
        }
        uint64[6] memory on = [uint64(60), 3599, 7 days, 14 days, 21 days, 28 days];
        for (uint256 i; i < on.length; ++i) {
            assertEq(read.loan(_borrow(vault, on[i])).tenor, on[i], "a set tenor opened at another term");
        }
    }

    /// @notice A vault refinance into a tenor off the set refuses after the hub opens it, at the term word; at 14 days the same refinance lands.
    function test_A5_AVaultRefinanceOffTheSet_RefusesAfterTheLend() public {
        uint256 id = _borrow(vault, 7 days);
        uint256 debt = ace.debtOf(id) + 100e6; // the successor's principal clears the old debt and its own fee
        vm.prank(borrower);
        vm.expectRevert(StocksCuratorTerms.TenorNotInSet.selector);
        vault.refinanceFor(id, address(stock), debt, 2 days, 0, 0, 0, 0, address(0), "");
        vm.prank(borrower);
        (uint256 newId,) = vault.refinanceFor(id, address(stock), debt, 14 days, 0, 0, 0, 0, address(0), "");
        assertEq(read.loan(newId).tenor, 14 days, "CONTROL: the set refinance did not land");
    }

    /// @notice S-25: the holder's own hub refinance reusing the claim is judged on its new term in the consent: 2 days is refused and moves nothing.
    /// @notice Refused, the reuse draws fresh cash, which a vault market never holds outside a vault call. At 59 minutes the same call lands.
    function test_A5_ADirectHubClaimReuseRefinance_OffTheSet_IsRefused() public {
        uint256 id = _borrow(vault, 7 days);
        _warpBy(1 hours);
        Loan memory before = read.loan(id);
        MigrateArgs memory m = MigrateArgs(id, before.market, before.debt, 2 days, OpenBounds(0, 0, 0), 0, address(0));
        vm.prank(borrower);
        vm.expectRevert(InsufficientCash.selector);
        ace.refinanceTo(m);
        assertEq(abi.encode(read.loan(id)), abi.encode(before), "a refused reuse moved the loan");
        m.newTenor = 59 minutes;
        vm.prank(borrower);
        uint256 newId = ace.refinanceTo(m);
        assertEq(read.loan(newId).tenor, 59 minutes, "CONTROL: the set reuse did not land");
    }

    /// @notice AERO's plain banded terms keep no set: they open at 10 and 30 days, consent to a 9-day term, and refinance into 12 days.
    function test_A5_PlainBandedTerms_AdmitSevenToThirtyDays() public {
        assertEq(read.loan(_borrow(aeroVault, 10 days)).tenor, 10 days, "the plain banded terms refused 10 days");
        uint256 id = _borrow(aeroVault, 30 days);
        assertTrue(aeroTerms.admitsExtension(_ext(id, uint64(_now() + 9 days)), ""), "the plain banded terms refused a 9-day term");
        uint256 debt = ace.debtOf(id) + 100e6;
        vm.prank(borrower);
        (uint256 newId,) = aeroVault.refinanceFor(id, address(stock), debt, 12 days, 0, 0, 0, 0, address(0), "");
        assertEq(read.loan(newId).tenor, 12 days, "the plain banded refinance did not land at 12 days");
    }

    /* ============================== THE UNNAMED TENOR (S-24) ============================== */

    /// @notice S-24: a borrow naming no tenor is a week on the stocks terms, not the row's minute; AERO's unnamed tenor is its row's shortest, a week too.
    function test_A5_AZeroTenorBorrow_IsSevenDays() public {
        assertEq(read.loan(_borrow(vault, 0)).tenor, 7 days, "an unnamed stocks tenor is not a week");
        assertEq(read.loan(_borrow(aeroVault, 0)).tenor, 7 days, "an unnamed AERO tenor is not its row's shortest");
    }

    /// @notice S-24: a refinance naming no tenor is a week on the stocks terms: a 30-minute loan's successor runs 7 days.
    function test_A5_AZeroTenorRefinance_IsSevenDays() public {
        uint256 id = _borrow(vault, 30 minutes);
        uint256 debt = ace.debtOf(id) + 100e6;
        vm.prank(borrower);
        (uint256 newId,) = vault.refinanceFor(id, address(stock), debt, 0, 0, 0, 0, 0, address(0), "");
        assertEq(read.loan(newId).tenor, 7 days, "an unnamed refinance tenor is not a week");
    }

    /// @notice S-24: every top-up asks the refinance answer naming no tenor, and still lands: the term and expiry are the loan's own.
    function test_A5_ATopUpStillLandsUnderTheMapping() public {
        uint256 id = _borrow(vault, 14 days);
        Loan memory before = read.loan(id);
        vm.prank(borrower);
        vault.drawMoreFor(id, 100e6, 0, 0, 0, "");
        Loan memory l = read.loan(id);
        assertEq(l.debt, before.debt + 100e6, "the top-up did not land");
        assertEq(l.tenor, 14 days, "the top-up moved the tenor");
        assertEq(l.expiry, before.expiry, "the top-up moved the expiry");
    }

    /* ============================== A WEEK ON THE RAIL (F-13) ============================== */

    /// @notice A stocks vault on a minute-to-59-minute rail never deploys: a top-up asks a week, which that rail would refuse every time.
    function test_A5_ASubHourRail_CannotDeploy() public {
        vm.expectRevert(StocksCuratorTerms.WeekOffRail.selector);
        this.deployStocks(60, 59 minutes);
    }

    function deployStocks(uint64 lo, uint64 hi) external {
        _deploy(true, lo, hi);
    }

    /// @notice A rail must hold a week at either end: 60 s to 59 minutes and 8 to 28 days refuse; a week alone, and a minute to 28 days, deploy.
    function test_A5_ARailWithoutAWeek_RefusesConstruction() public {
        vm.expectRevert(StocksCuratorTerms.WeekOffRail.selector);
        _stocksTerms(address(0xBEEF), 60, 59 minutes, 0, 0);
        vm.expectRevert(StocksCuratorTerms.WeekOffRail.selector);
        _stocksTerms(address(0xBEEF), 8 days, 28 days, 0, 0);
        assertEq(_stocksTerms(address(0xBEEF), 7 days, 7 days, 0, 0).MIN_TENOR(), 7 days, "CONTROL: a week-only rail did not deploy");
        assertEq(_stocksTerms(address(0xBEEF), 60, 28 days, 0, 0).MAX_TENOR(), 28 days, "CONTROL: the stocks rail did not deploy");
    }

    /// @notice A row must hold a week too, at construction and on a curator's submit: 60 s to 59 minutes and 8 to 28 days refuse, a week alone lands.
    function test_A5_ARowWithoutAWeek_IsRefused() public {
        vm.expectRevert(StocksCuratorTerms.WeekOffRail.selector);
        _stocksTerms(address(0xBEEF), 60, 28 days, 60, 59 minutes);
        address curator = vault.CURATOR();
        vm.prank(curator);
        vm.expectRevert(StocksCuratorTerms.WeekOffRail.selector);
        bt.submitCollateral(address(stock), _row(60, 59 minutes));
        vm.prank(curator);
        vm.expectRevert(StocksCuratorTerms.WeekOffRail.selector);
        bt.submitCollateral(address(stock), _row(8 days, 28 days));
        vm.prank(curator);
        bt.submitCollateral(address(stock), _row(7 days, 7 days));
        (Row memory pending,) = bt.pendingRowOf(address(stock));
        assertEq(pending.maxTenor, 7 days, "CONTROL: a week-only row was not submitted");
    }

    /* ============================== THE TOP-UP FLOOR (S-23 c) ============================== */

    /// @notice S-23(c): a top-up must leave the lesser of the tenor and a week. A 14-day loan tops up with a week left, not a second less.
    /// @notice A 30-minute loan tops up in its opening block, with its whole tenor left, and not a second later.
    function test_A5_ATopUpUnderMinOfTenorAndAWeekLeft_Refuses() public {
        uint256 id = _borrow(vault, 14 days);
        uint64 x = read.loan(id).expiry;
        _at(x - 7 days);
        vm.prank(borrower);
        vault.drawMoreFor(id, 100e6, 0, 0, 0, "");
        assertEq(read.loan(id).expiry, x, "CONTROL: the top-up with a week left did not land");
        _warpBy(1);
        vm.prank(borrower);
        vm.expectRevert(StocksCuratorTerms.TermLeftTooShort.selector);
        vault.drawMoreFor(id, 100e6, 0, 0, 0, "");
        uint256 short = _borrow(vault, 30 minutes);
        vm.prank(borrower);
        vault.drawMoreFor(short, 100e6, 0, 0, 0, "");
        _warpBy(1);
        vm.prank(borrower);
        vm.expectRevert(StocksCuratorTerms.TermLeftTooShort.selector);
        vault.drawMoreFor(short, 100e6, 0, 0, 0, "");
    }

    /* ============================== THE BLACKOUT (S-29) ============================== */

    /// @notice S-29: the lit seconds a week (outside Sat 00:00 to Mon 01:30) at which an open or extension refuses, per tenor in the set.
    /// @notice 60 s and 30 min: 4.5 h. 59m59s: 4h59m59s. Every weekly: 4.5 h.
    function test_A5_ExtensionBlackoutTable() public view {
        uint256[7] memory t = [uint256(60), 30 minutes, 59 minutes + 59, 7 days, 14 days, 21 days, 28 days];
        uint256[7] memory want = [uint256(4.5 hours), 4.5 hours, 4 hours + 59 minutes + 59, 4.5 hours, 4.5 hours, 4.5 hours, 4.5 hours];
        for (uint256 i; i < t.length; ++i) {
            assertEq(_refusedLitSeconds(t[i]), want[i], string.concat("the blackout at ", vm.toString(t[i])));
        }
    }

    /// @dev The week from Monday 00:00 cut at every point where refusal or the window can change; each piece is checked constant and summed.
    /// @dev The window's Monday end is cut in this week, at 01:30 after `w0`, so the window's two pieces are both inside it.
    function _refusedLitSeconds(uint256 tenor) internal view returns (uint256 sum) {
        uint256 w0 = SAT - 5 days;
        uint256[6] memory cut = [w0, _inWeek(w0, FRI_20, tenor), _inWeek(w0, MON_02 + 7 days, tenor), SAT, MON_0130 - 7 days, w0 + 7 days];
        for (uint256 i = 1; i < cut.length; ++i) {
            for (uint256 j = i; j > 0 && cut[j] < cut[j - 1]; --j) {
                (cut[j], cut[j - 1]) = (cut[j - 1], cut[j]);
            }
        }
        for (uint256 i; i + 1 < cut.length; ++i) {
            if (cut[i + 1] == cut[i]) continue;
            bool a = _refusedLit(cut[i], tenor);
            assertEq(_refusedLit(cut[i + 1] - 1, tenor), a, "a piece of the week is not constant");
            if (a) sum += cut[i + 1] - cut[i];
        }
    }

    /// @dev The start in `w0`'s week whose expiry at `tenor` falls on `edge`'s weekly phase; five weeks of headroom cover the set's longest tenor.
    function _inWeek(uint256 w0, uint256 edge, uint256 tenor) internal pure returns (uint256) {
        return w0 + (edge + 35 days - tenor - w0) % 7 days;
    }

    function _refusedLit(uint256 s, uint256 tenor) internal view returns (bool) {
        bool window = (s + 7 days - 2 days) % 7 days < 49 hours + 30 minutes;
        return !window && (!bt.tenorAllowed(tenor) || bt.weekendExpiry(s + tenor));
    }

    /// @notice FUZZ: at any lit hour, a sub-hour term's consent is a yes exactly when its expiry is outside the band, so none lands in it.
    function testFuzz_A5_NoSubHourExpiryInTheBand(uint256 s, uint256 tenor) public {
        uint256 id = _borrow(vault, 7 days);
        s = bound(s, _now() + 1 hours, _now() + 60 days);
        tenor = bound(tenor, 60, 3599);
        _at(s);
        assertEq(bt.admitsExtension(_ext(id, uint64(s + tenor)), ""), !_inBand(s + tenor), "a sub-hour consent is not the band's complement");
    }

    /* ============================== HOLDS, THE GRACE, THE ASK (S-27, S-30) ============================== */

    /// @notice S-27: at a 60 s minTenor the hold is 30 s, and inert in door mode: a stranger's buy of a settled pot refuses `NoInventoryAsk`.
    function test_A5_DoorMode_BuyInventoryRefusesNoInventoryAsk_AtAThirtySecondHold() public {
        assertEq(MarketInit.inventoryHold(RAIL_MIN), 30, "premise: a minute's market holds for 30 s");
        uint256 id = _borrow(vault, 60);
        _warpTo(read.loan(id).expiry);
        vm.prank(stranger);
        ace.forceClose(id);
        _warpBy(31);
        usdc.mint(stranger, 10_000e6);
        vm.startPrank(stranger);
        usdc.approve(address(ace), type(uint256).max);
        vm.expectRevert(NoInventoryAsk.selector);
        ace.buyInventory(id, 10_000e6, 0, stranger);
        vm.stopPrank();
    }

    /// @notice S-30: a short loan opened inside a silence over G expires in the hold after the print that ends it: the take waits, a repay lands free.
    /// @notice Unrepaid, the take lands when the hold ends, at the post-hold record.
    function test_A5_AShortExpiryInAHold_RepaysFree_ThenTakesAtThePostHoldRecord() public {
        _warpBy(13 hours); // a silence past G, still lit: the round has stood HOLD and is under S
        uint256 id = _borrow(vault, 59 minutes);
        uint64 x = read.loan(id).expiry;
        _warpTo(x - 20 minutes);
        feed.pushAnswer(PX); // the print ending the silence: dark for HOLD, past the expiry
        _warpTo(x);
        vm.expectRevert(NoRecordPrice.selector);
        ace.forceClose(id);
        uint256 snap = vm.snapshotState();
        uint256 debt = ace.debtOf(id);
        vm.prank(borrower);
        ace.repay(id, debt);
        assertEq(read.unitsOwedOf(id, borrower), UNITS, "the repay inside the hold did not return every unit");
        vm.revertToState(snap);
        _warpTo(x - 20 minutes + HOLD);
        uint256 v = rec.minPrice(address(usdc), address(stock));
        assertGt(v, 0, "premise: the record is lit once the hold ends");
        vm.prank(stranger);
        ace.forceClose(id);
        uint256 taken = UNITS - read.unitsOwedOf(id, borrower);
        MarketParams memory mp = ace.idToMarketParams(read.loan(id).market);
        assertEq(taken, FullMath.mulDivRoundingUp(debt, Q96, mp.price), "the post-hold take is not the need at the market's price");
    }

    /// @notice S-30: after a sequencer outage the record is dark for its grace; a short expiry inside it refuses the take, and the borrower repays first.
    function test_A5_AShortExpiryInTheSequencerGrace_RepaysBeforeTheTake() public {
        uint256 id = _borrow(vault, 30 minutes);
        uint64 x = read.loan(id).expiry;
        seq.setStatus(1, _now() + 1); // down a second after the open
        _warpTo(x - 10 minutes);
        seq.setStatus(0, _now()); // back up: the grace runs an hour from here, past the expiry
        _warpTo(x);
        vm.expectRevert(NoRecordPrice.selector);
        ace.forceClose(id);
        uint256 debt = ace.debtOf(id);
        vm.prank(borrower);
        ace.repay(id, debt);
        assertEq(read.unitsOwedOf(id, borrower), UNITS, "the repay in the grace did not return every unit");
    }

    /* ============================== THE LAST QUARTER, THE COLLECT (S-26, S-31) ============================== */

    /// @notice S-26: unapproved, the vault is a non-holder at the hub and renews a 60 s loan only in its last quarter, its last 15 s.
    function test_A5_AnUnapprovedExtendForLandsOnlyInTheLastQuarter() public {
        vm.prank(borrower);
        titles.setApprovalForAll(address(vault), false);
        uint256 id = _borrow(vault, 60);
        uint64 x = read.loan(id).expiry;
        _warpTo(x - 16);
        uint256 fee = _extendFee(id);
        vm.prank(borrower);
        usdc.approve(address(vault), type(uint256).max);
        vm.prank(borrower);
        vm.expectRevert(ExtensionTooEarly.selector);
        vault.extendFor(id, fee, 0, "", "");
        _warpTo(x - 15);
        fee = _extendFee(id);
        vm.prank(borrower);
        vault.extendFor(id, fee, 0, "", "");
        assertEq(read.loan(id).expiry, _now() + 60, "the last-quarter renewal did not land");
    }

    function _extendFee(uint256 id) internal view returns (uint256) {
        Loan memory l = read.loan(id);
        MarketParams memory mp = ace.idToMarketParams(l.market);
        return LoanMath.originationFee(read.debtOf(id), uint64(_now()) + l.tenor - l.expiry, mp.lenderAprBps);
    }

    uint256 internal constant COLLECT_GAS_PER_ID = 400_000; // the pin: measured per id, with headroom; a regression past it is a finding

    /// @notice S-31: a batch collect of expired 60 s loans costs the keeper a pinned figure per id, measured on four ids against one.
    function test_A5_ACollectBatchOfShortExpiries_GasPerId() public {
        uint256[] memory one = new uint256[](1);
        uint256[] memory four = new uint256[](4);
        one[0] = _shortLoan();
        for (uint256 i; i < 4; ++i) {
            four[i] = _shortLoan();
        }
        _warpTo(read.loan(four[3]).expiry);
        uint256 snap = vm.snapshotState();
        vm.prank(stranger);
        uint256 g = gasleft();
        bt.collectForfeited(one);
        uint256 gOne = g - gasleft();
        vm.revertToState(snap);
        vm.prank(stranger);
        g = gasleft();
        bt.collectForfeited(four);
        uint256 gFour = g - gasleft();
        uint256 perId = (gFour - gOne) / 3;
        console2.log(string.concat("COLLECT one=", vm.toString(gOne), " perId=", vm.toString(perId)));
        assertLe(perId, COLLECT_GAS_PER_ID, "a short expiry's collect costs more per id than the pin");
    }

    /// @dev A minimum 60 s loan on one unit.
    function _shortLoan() internal returns (uint256) {
        vm.prank(borrower);
        return vault.borrow(BorrowRequest(address(stock), 1e18, 100e6, 60, 0, 0, 0), "", "");
    }
}
