// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {Ace} from "../../../src/ace/hub/Ace.sol";
import {PolicyRefused} from "../../../src/ace/hub/Borrower.sol";
import {Loan, MarketParams} from "../../../src/ace/hub/Types.sol";
import {Extension, IRollPolicy} from "../../../src/interfaces/IRollPolicy.sol";
import {HeldOracleRecord} from "../../../src/oracle/HeldOracleRecord.sol";
import {AceVault} from "../../../src/vault/AceVault.sol";
import {CapListing, ProductConfig} from "../../../src/vault/libraries/AceVaultCaps.sol";
import {BorrowRequest, VaultConfig} from "../../../src/vault/libraries/AceVaultFlows.sol";
import {BandedCuratorTerms} from "../../../src/vault/curated/BandedCuratorTerms.sol";
import {StocksCuratorTerms} from "../../../src/vault/curated/StocksCuratorTerms.sol";
import {CuratorTermsConfig, Listing, Row} from "../../../src/vault/curated/CuratorTerms.sol";
import {MockERC20} from "../../mocks/MockERC20.sol";
import {MockAggregator} from "../../mocks/MockAggregator.sol";
import {MockSequencerFeed} from "../../mocks/MockSequencerFeed.sol";
import {AceFixtures} from "../../utils/AceFixtures.sol";
import {AceReader} from "../../utils/AceReader.sol";
import {BandedVaults} from "../../utils/BandedVaults.sol";
import {VaultSeed} from "../../utils/VaultSeed.sol";
import {WarpClock} from "../../utils/WarpClock.sol";

/// @title BandedTermsWeekdayExpiryTest
/// @notice A-4.1, in its A-6 class: the stocks terms refuse any loan whose expiry lands between Friday 20:00 and Monday 02:00 UTC.
/// @notice At open in `borrowTerms`, on an extension in `admitsExtension`, and on a refinance at the successor's own expiry; a top-up moves no expiry.
/// @notice Plain banded terms, AERO's, refuse none of them.
/// @dev The record is a plain held record over a feed that prints through the weekend, so only the terms can refuse.
/// @dev Every term asked of the stocks terms is on their tenor set, so the band alone decides; the stocks vault takes the stocks config's rail.
contract BandedTermsWeekdayExpiryTest is WarpClock {
    uint256 internal constant SAT = 1_795_824_000; // Sat 28 Nov 2026 00:00 UTC
    uint256 internal constant FRI_20 = SAT - 4 hours; // the band opens: Friday 20:00 UTC
    uint256 internal constant MON_02 = SAT + 50 hours; // the band closes: Monday 02:00 UTC
    uint64 internal constant MIN_T = 7 days; // the unnamed tenor on both terms, and AERO's rail floor
    uint64 internal constant MAX_T = 30 days; // AERO's rail ceiling
    uint64 internal constant STOCKS_MIN = 1 minutes; // the stocks config's rail
    uint64 internal constant STOCKS_MAX = 28 days;
    uint256 internal constant UNITS = 10e18;
    uint256 internal constant PRINCIPAL = 3000e6;
    int256 internal constant PX = 700e8;

    Ace internal ace;
    AceReader internal read;
    MockERC20 internal usdc;
    MockERC20 internal stock;
    MockAggregator internal feed;
    HeldOracleRecord internal rec;
    AceVault internal vault; // on the stocks terms: a stock vault
    StocksCuratorTerms internal bt;
    AceVault internal aeroVault; // on plain banded terms: AERO's shape
    BandedCuratorTerms internal aeroTerms;

    address internal borrower = address(0xB0BA);
    address internal alice = address(0xA11CE);

    function setUp() public {
        _warpTo(SAT - 30 days);
        usdc = new MockERC20("USD Coin", "USDC", 6);
        stock = new MockERC20("Coinbase Stock", "STKc", 18);
        (ace,) = AceFixtures.newAceWithEscrow(AceFixtures.TREASURY);
        read = new AceReader(address(ace));
        feed = new MockAggregator(8, PX);
        MockSequencerFeed seq = new MockSequencerFeed();
        seq.setStatus(0, 1);
        rec = new HeldOracleRecord(address(feed), address(usdc), address(stock), 25 hours, address(seq), 3600);
        BandedCuratorTerms t;
        (vault, t) = _deploy(true);
        bt = StocksCuratorTerms(address(t));
        (aeroVault, aeroTerms) = _deploy(false);
        _fund();
    }

    function _cfg() internal view returns (VaultConfig memory) {
        return VaultConfig({
            ace: address(ace), asset: address(usdc), curator: address(0x2506), guardian: address(0xB6BE), perfFeeBps: 1000, vestWindow: 7 days, seed: 1e6
        });
    }

    /// @dev A door vault on the stocks terms when `stocks`, else on plain banded terms, its row and total capped at 50,000 USDC, and 50,000 USDC in it.
    /// @dev The stocks vault's rail is a minute to 28 days, AERO's 7 to 30 days.
    function _deploy(bool stocks) internal returns (AceVault v, BandedCuratorTerms t) {
        (uint64 lo, uint64 hi) = stocks ? (STOCKS_MIN, STOCKS_MAX) : (MIN_T, MAX_T);
        address predicted = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        Listing[] memory l = new Listing[](1);
        l[0] = Listing({collateral: address(stock), row: Row({record: address(rec), bufferBps: 4000, lenderAprBps: 1200, minTenor: lo, maxTenor: hi})});
        CuratorTermsConfig memory c = CuratorTermsConfig({
            vault: predicted,
            ace: address(ace),
            asset: address(usdc),
            settings: address(0),
            minPrincipal: 10e6,
            coverageWad: 1.25e18,
            timelock: 3 days,
            minTenor: lo,
            maxTenor: hi,
            door: true,
            inKind: false
        });
        t = stocks ? new StocksCuratorTerms(c, l, BandedVaults.ruled()) : new BandedCuratorTerms(c, l, BandedVaults.ruled());
        VaultSeed.fund(_cfg(), predicted);
        ProductConfig memory pc = ProductConfig({terms: address(t), drainable: true, capTimelock: 1 days, minTenor: lo, maxTenor: hi});
        CapListing[] memory caps = new CapListing[](2);
        caps[0] = CapListing(address(stock), 50_000e6);
        caps[1] = CapListing(predicted, 50_000e6);
        v = new AceVault(_cfg(), pc, caps, "40A-TERM-STOCKS-USDC", "40A-TERM-STOCKS-USDC");
        require(address(v) == predicted, "rig: the vault landed off its predicted address");
        usdc.mint(alice, 50_000e6);
        vm.startPrank(alice);
        usdc.approve(address(v), 50_000e6);
        v.deposit(50_000e6, alice);
        vm.stopPrank();
    }

    /// @dev The borrower's collateral, fee and repay cash, and its approvals to both vaults, the hub and custody.
    function _fund() internal {
        usdc.mint(borrower, 1_000_000e6);
        stock.mint(borrower, 1000e18);
        vm.startPrank(borrower);
        usdc.approve(address(ace), type(uint256).max);
        stock.approve(address(vault), type(uint256).max);
        stock.approve(address(aeroVault), type(uint256).max);
        IERC721(ace.POSITION_TITLE()).setApprovalForAll(address(vault), true);
        IERC721(ace.POSITION_TITLE()).setApprovalForAll(address(aeroVault), true);
        vm.stopPrank();
    }

    /// @dev Move forward to `t` with the feed printing up to an hour before it, so the record is lit there; the clock never runs back.
    function _at(uint256 t) internal {
        if (_now() + 1 hours < t) _warpTo(t - 1 hours);
        feed.pushAnswer(PX);
        _warpTo(t);
    }

    function _request(uint64 tenor) internal view returns (BorrowRequest memory) {
        return BorrowRequest({collateral: address(stock), units: UNITS, principal: PRINCIPAL, tenor: tenor, minPayout: 0, minBufferWad: 0, deadline: 0});
    }

    function _borrow(AceVault v, uint64 tenor) internal returns (uint256 loanId) {
        vm.prank(borrower);
        loanId = v.borrow(_request(tenor), "", "");
    }

    /// @dev Band membership in day-and-hour words, by solady's `weekday` (1 Monday, 7 Sunday): Friday from 20:00, the weekend, Monday to 02:00.
    function _inBand(uint256 x) internal pure returns (bool) {
        uint256 d = ((x / 86400 + 3) % 7) + 1;
        uint256 s = x % 86400;
        return (d == 5 && s >= 20 hours) || d == 6 || d == 7 || (d == 1 && s < 2 hours);
    }

    /// @dev The extension a holder's extend would hand the vault, its new expiry set to `newExpiry`.
    function _ext(uint256 loanId, uint64 newExpiry) internal view returns (Extension memory e) {
        Loan memory l = read.loan(loanId);
        MarketParams memory mp = ace.idToMarketParams(l.market);
        (e.caller, e.loanId, e.borrower, e.units, e.debt, e.newDebt) = (borrower, loanId, l.borrower, l.collateralUnits, l.debt, l.debt);
        (e.expiry, e.newExpiry, e.src, e.dst) = (l.expiry, newExpiry, mp, mp);
    }

    /* ============================== AT OPEN ============================== */

    /// @notice Both edges at open, to the second: an expiry at Fri 19:59:59 lands, 20:00:00 refuses; Mon 01:59:59 refuses, 02:00:00 lands.
    function test_WeekdayExpiry_TheOpenBand_ToTheSecond() public {
        _at(FRI_20 - MIN_T - 1);
        uint256 id = _borrow(vault, 0);
        assertEq(read.loan(id).expiry, FRI_20 - 1, "premise: the loan expires a second before the band");
        _at(FRI_20 - MIN_T);
        _expectOpenRefused();
        _at(MON_02 - MIN_T - 1);
        _expectOpenRefused();
        _at(MON_02 - MIN_T);
        id = _borrow(vault, 0);
        assertEq(read.loan(id).expiry, MON_02, "premise: the loan expires as the band closes");
    }

    function _expectOpenRefused() internal {
        vm.expectRevert(StocksCuratorTerms.WeekendExpiry.selector);
        bt.borrowTerms(borrower, _request(0), "");
        vm.prank(borrower);
        vm.expectRevert(StocksCuratorTerms.WeekendExpiry.selector);
        vault.borrow(_request(0), "", "");
    }

    /// @notice An asked tenor is the one judged: from Monday 01:30 a week's loan and a fortnight's refuse, a 59-minute one expiring at 02:29 lands.
    function test_WeekdayExpiry_TheAskedTenorIsJudged() public {
        _at(MON_02 - MIN_T - 30 minutes);
        _expectOpenRefused();
        vm.expectRevert(StocksCuratorTerms.WeekendExpiry.selector);
        bt.borrowTerms(borrower, _request(14 days), "");
        uint256 id = _borrow(vault, 59 minutes);
        assertFalse(_inBand(read.loan(id).expiry), "premise: a 59-minute loan from Monday 01:30 expires after 02:00");
    }

    /* ============================== ON AN EXTENSION ============================== */

    /// @notice Both edges on an extension, to the second: the terms' consent, and the vault's, turn on the new expiry alone, each asked half an hour out.
    function test_WeekdayExpiry_TheExtensionBand_ToTheSecond() public {
        _at(MON_02 - MIN_T);
        uint256 id = _borrow(vault, 0); // live through every edge: it expires as the band closes
        uint64[4] memory x = [uint64(FRI_20 - 1), uint64(FRI_20), uint64(MON_02 - 1), uint64(MON_02)];
        bool[4] memory yes = [true, false, false, true];
        for (uint256 i; i < 4; ++i) {
            _at(x[i] - 30 minutes); // the new term is half an hour, on the set, so the band alone decides
            Extension memory e = _ext(id, x[i]);
            assertEq(bt.admitsExtension(e, ""), yes[i], string.concat("the terms' consent at the edge ", vm.toString(i)));
            bytes4 want = yes[i] ? IRollPolicy.admitsExtension.selector : bytes4(0);
            assertEq(vault.admitsExtension(e, ""), want, string.concat("the vault's consent at the edge ", vm.toString(i)));
        }
    }

    /// @notice FAIRNESS: a holder refused an extension into the band moves nothing and can repay then; earlier in the term, or after Monday 02:00, it extends.
    function test_WeekdayExpiry_AnExtensionIntoTheBand_RefusedAndMovesNothing_EarlierOrLaterLands() public {
        _at(FRI_20 - 4 days - 8 hours);
        uint256 id = _borrow(vault, 0);
        _at(FRI_20 - 1 hours);
        uint256 snap = vm.snapshotState();
        vm.prank(borrower);
        ace.extend(id, 0, "");
        assertEq(read.loan(id).expiry, FRI_20 - 1 hours + MIN_T, "CONTROL: an extension earlier in the term did not land");
        vm.revertToState(snap);
        _at(FRI_20 + 1 hours);
        Loan memory before = read.loan(id);
        uint256 cash = usdc.balanceOf(borrower);
        vm.prank(borrower);
        vm.expectRevert(PolicyRefused.selector);
        ace.extend(id, 0, "");
        Loan memory l = read.loan(id);
        assertEq(abi.encode(l), abi.encode(before), "a refused extension moved the loan");
        assertEq(usdc.balanceOf(borrower), cash, "a refused extension moved the holder's cash");
        vm.prank(borrower);
        ace.repay(id, 100e6);
        assertEq(read.loan(id).debt, before.debt - 100e6, "repay was refused beside the refused extension");
        _at(MON_02 + 1 hours);
        vm.prank(borrower);
        ace.extend(id, 0, "");
        assertEq(read.loan(id).expiry, MON_02 + 1 hours + MIN_T, "CONTROL: an extension after Monday 02:00 did not land");
    }

    /* ============================== ON A REFINANCE, AND A TOP-UP ============================== */

    /// @notice A refinance whose successor would expire in the band refuses `WeekendExpiry`; asked a tenor that clears it, the same refinance lands.
    function test_WeekdayExpiry_ARefinanceIntoTheBand_Refuses() public {
        _at(FRI_20 - 10 days);
        uint256 id = _borrow(vault, 0);
        _at(MON_02 - MIN_T - 30 minutes);
        assertTrue(_inBand(_now() + MIN_T), "premise: a week from now is in the band");
        uint256 debt = ace.debtOf(id) + 100e6; // the successor's principal clears the old debt and its own fee
        vm.prank(borrower);
        vm.expectRevert(StocksCuratorTerms.WeekendExpiry.selector);
        vault.refinanceFor(id, address(stock), debt, MIN_T, 0, 0, 0, 0, address(0), "");
        vm.prank(borrower);
        (uint256 newId,) = vault.refinanceFor(id, address(stock), debt, 59 minutes, 0, 0, 0, 0, address(0), "");
        assertFalse(_inBand(read.loan(newId).expiry), "CONTROL: the successor expires in the band");
    }

    /// @notice A top-up moves no expiry, so it lands at any hour, a Friday evening's included, when a refinance at a week would refuse.
    function test_WeekdayExpiry_TheBandNeverRefusesATopUp() public {
        _at(FRI_20 - 10 days);
        uint256 id = _borrow(vault, STOCKS_MAX); // a top-up must leave the lesser of its tenor and a week of term
        uint64 x = read.loan(id).expiry;
        _at(FRI_20 + 1 hours - MIN_T);
        assertTrue(_inBand(_now() + MIN_T), "premise: a week from now is in the band");
        vm.prank(borrower);
        vault.drawMoreFor(id, 100e6, 0, 0, 0, "");
        assertEq(read.loan(id).expiry, x, "the top-up moved the expiry");
    }

    /* ============================== THE FLAG ============================== */

    /// @notice Plain banded terms refuse nothing: AERO's shape opens, extends and refinances into the band; only the stocks class answers WEEKDAY_EXPIRY.
    function test_WeekdayExpiry_PlainBandedTerms_RefuseNothing() public {
        assertTrue(bt.WEEKDAY_EXPIRY(), "the stocks terms do not answer WEEKDAY_EXPIRY");
        (bool answers,) = address(aeroTerms).staticcall(abi.encodeWithSignature("WEEKDAY_EXPIRY()"));
        assertFalse(answers, "the plain banded terms answer WEEKDAY_EXPIRY");
        _at(FRI_20 - MIN_T);
        uint256 id = _borrow(aeroVault, 0);
        assertTrue(_inBand(read.loan(id).expiry), "premise: the plain banded loan expires in the band");
        assertTrue(aeroTerms.admitsExtension(_ext(id, uint64(SAT + 12 hours)), ""), "the plain banded terms refused an extension into the band");
        _at(FRI_20 + 1 hours - MIN_T);
        uint256 debt = ace.debtOf(id) + 100e6; // the successor's principal clears the old debt and its own fee
        vm.prank(borrower);
        (uint256 newId,) = aeroVault.refinanceFor(id, address(stock), debt, MIN_T, 0, 0, 0, 0, address(0), "");
        assertTrue(_inBand(read.loan(newId).expiry), "premise: the plain banded successor expires in the band");
    }

    /// @notice FUZZ against solady's `weekday`: the terms consent to an extension exactly when its new expiry is outside Friday 20:00 to Monday 02:00 UTC.
    function testFuzz_WeekdayExpiry_TheBandIsFridayEveningToMondayTwo(uint256 x) public {
        _at(FRI_20 - 10 days);
        uint256 id = _borrow(vault, 0);
        x = bound(x, _now() + MIN_T, _now() + 800 days);
        _at(x - MIN_T); // the new term is a week, on the set, so the band alone decides
        assertEq(bt.admitsExtension(_ext(id, uint64(x)), ""), !_inBand(x), "the band is not Friday 20:00 to Monday 02:00 UTC");
    }
}
