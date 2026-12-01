// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {PolicyRefused} from "../../../src/ace/hub/Borrower.sol";
import {Loan, MarketParams} from "../../../src/ace/hub/Types.sol";
import {CuratorTerms, Listing, Row} from "../../../src/vault/curated/CuratorTerms.sol";
import {PriceGrid} from "../../../src/vault/libraries/PriceGrid.sol";
import {IPersistenceRecord} from "../../../src/interfaces/IPersistenceRecord.sol";
import {Extension, IRollPolicy} from "../../../src/interfaces/IRollPolicy.sol";
import {RefinanceRequest} from "../../../src/interfaces/IVaultTerms.sol";
import {AceFixtures} from "../../utils/AceFixtures.sol";
import {MockPersistenceRecord} from "../../mocks/MockPersistenceRecord.sol";
import {CuratedVaults} from "../../utils/CuratedVaults.sol";
import {AceVaultBaseRig} from "./AceVaultBaseRig.sol";

/// @title CuratorTermsExtensionLegTest
/// @notice The extension leg is the refinance leg: the row still names the market, and today's BUFFERED minimum covers its price.
/// @notice So the vault consents to an extension exactly while it would keep the loan's market on a refinance, never on the bare record.
/// @dev The rig lends at the record less a tenth; a record between the market's price and that price over the buffer splits the two legs.
contract CuratorTermsExtensionLegTest is AceVaultBaseRig {
    uint256 internal constant MIN_P = 10e6;
    uint256 internal constant COVERAGE = 1.4e18;
    uint16 internal constant BUFFER_BPS = 1000;
    uint16 internal constant RATE_BPS = 40;

    CuratorTerms internal ct;

    function setUp() public override {
        super.setUp();
        vault = CuratedVaults.direct(_cfg(), CuratedVaults.Terms(MIN_P, COVERAGE, CAP_LOCK, UNCAPPED), _listings(), "Leg", "lVLT");
        ct = CuratedVaults.terms(vault);
        _lp(alice, LP_CASH);
        IERC721 titles = IERC721(ace.POSITION_TITLE());
        vm.prank(borrower);
        titles.setApprovalForAll(address(vault), true);
    }

    function _listings() internal view returns (Listing[] memory l) {
        l = new Listing[](1);
        l[0] = Listing({
            collateral: address(coll), row: Row({record: address(record), bufferBps: BUFFER_BPS, lenderAprBps: RATE_BPS, minTenor: TENOR, maxTenor: RAIL_MAX})
        });
    }

    /// @dev A loan through the vault at the row's shortest term, the record at twice par.
    function _loan() internal returns (uint256 loanId) {
        loanId = _borrow();
    }

    /// @dev Whether today's refinance answer keeps the loan's own market.
    function _refiKeeps(uint256 loanId) internal view returns (bool) {
        RefinanceRequest memory r = RefinanceRequest(address(coll), PRINCIPAL, 0, 0, 0, 0, 0, address(0));
        (MarketParams memory mp,) = ct.refinanceTerms(borrower, loanId, r, "");
        return keccak256(abi.encode(mp)) == ace.loanMarket(loanId);
    }

    /// @dev The record at `m`, its last print with it.
    function _recordAt(uint256 m) internal {
        record.setMinPrice(m);
        record.setObserved(m);
    }

    /// @notice A record at the market's price admits nothing: the buffered minimum sits a tenth under it, so the vault would not lend there now.
    function test_ARecordAtThePrice_RefusesTheExtension() public {
        uint256 loanId = _loan();
        uint256 p = ace.idToMarketParams(ace.loanMarket(loanId)).price;
        _recordAt(p);
        assertGe(record.minPrice(address(usdc), address(coll)), p, "premise: the bare record covers the price");
        assertLt(Math.mulDiv(p, 10_000 - BUFFER_BPS, 10_000), p, "premise: the buffered minimum does not");
        Extension memory e = _ext(loanId);
        assertFalse(ct.admitsExtension(e, ""), "the terms consent to an extension at a price they would not lend at");
        assertTrue(vault.admitsExtension(e, "") != IRollPolicy.admitsExtension.selector, "the vault's roll policy consents");
        assertFalse(_refiKeeps(loanId), "premise: a refinance would move the loan to today's market");
    }

    /// @notice The holder's own extend at the hub is refused at a record the vault would not lend at, and lands once the record recovers.
    function test_TheHoldersExtendIsRefusedUnderTheBufferedLeg() public {
        uint256 loanId = _loan();
        uint256 p = ace.idToMarketParams(ace.loanMarket(loanId)).price;
        _warpBy(1 days);
        _fundFee(borrower);
        _recordAt(p);
        vm.prank(borrower);
        vm.expectRevert(PolicyRefused.selector);
        ace.extend(loanId, 0, "");
        _recordAt(AceFixtures.px(2e18, address(usdc), address(coll)));
        vm.prank(borrower);
        ace.extend(loanId, 0, "");
        Loan memory l = read.loan(loanId);
        assertEq(l.expiry, _now() + l.tenor, "CONTROL: the extension landed at the opening record");
    }

    /// @notice FUZZ: at any record the extension answer is the refinance answer, the loan's own market kept exactly when it is consented.
    function testFuzz_TheExtensionLegIsTheRefinanceLeg(uint256 humanWad) public {
        uint256 loanId = _loan();
        _recordAt(AceFixtures.px(bound(humanWad, 1.5e18, 2.5e18), address(usdc), address(coll)));
        assertEq(ct.admitsExtension(_ext(loanId), ""), _refiKeeps(loanId), "the extension leg is not the refinance leg");
    }

    /// @notice The edge, exactly: consented while the buffered minimum is at the price, refused one atom of record under it.
    function test_TheLegTurnsAtTheBufferedMinimum() public {
        uint256 loanId = _loan();
        uint256 p = ace.idToMarketParams(ace.loanMarket(loanId)).price;
        uint256 m = Math.mulDiv(p, 10_000, 10_000 - BUFFER_BPS, Math.Rounding.Ceil);
        _recordAt(m);
        assertGe(Math.mulDiv(m, 10_000 - BUFFER_BPS, 10_000), p, "premise: the buffered minimum is at the price");
        assertTrue(ct.admitsExtension(_ext(loanId), ""), "consent at the buffered minimum");
        _recordAt(m - 1);
        assertLt(Math.mulDiv(m - 1, 10_000 - BUFFER_BPS, 10_000), p, "premise: one atom under, it is not");
        assertFalse(ct.admitsExtension(_ext(loanId), ""), "consent one atom under the buffered minimum");
    }

    /// @dev Put `w` live for the rig collateral after the timelock.
    function _setRow(Row memory w) internal {
        vm.prank(curator);
        ct.submitCollateral(address(coll), w);
        _warpBy(CAP_LOCK);
        ct.accept(address(coll));
    }

    function _row(uint256 bufferBps) internal view returns (Row memory) {
        return Row({record: address(record), bufferBps: uint16(bufferBps), lenderAprBps: RATE_BPS, minTenor: TENOR, maxTenor: RAIL_MAX});
    }

    /// @notice FUZZ: at any buffer the row moves to and any record, the extension answer is the refinance answer, and both are the stated leg.
    /// @notice The leg, stated apart from the code: the record's minimum less the row's buffer, rounded down, at or over the market's price.
    function testFuzz_TheLegsAgree_AtAnyBufferAndRecord(uint256 bufferBps, uint256 humanWad) public {
        uint256 loanId = _loan();
        bufferBps = bound(bufferBps, 0, 9999);
        _setRow(_row(bufferBps));
        _recordAt(AceFixtures.px(bound(humanWad, 0.01e18, 50e18), address(usdc), address(coll)));
        uint256 p = ace.idToMarketParams(ace.loanMarket(loanId)).price;
        uint256 m = record.minPrice(address(usdc), address(coll));
        bool consent = ct.admitsExtension(_ext(loanId), "");
        assertEq(consent, _refiKeeps(loanId), "the extension leg is not the refinance leg");
        assertEq(consent, m * (10_000 - bufferBps) / 10_000 >= p, "the leg is not the buffered minimum against the price");
    }

    /// @notice FUZZ: a row that names another market, by record, rate or either tenor, refuses the extension and moves the refinance, at any record.
    function testFuzz_ARowNamingAnotherMarket_RefusesBothLegs(uint256 leg, uint256 humanWad) public {
        uint256 loanId = _loan();
        Row memory w = _row(BUFFER_BPS);
        leg = bound(leg, 0, 3);
        if (leg == 0) w.lenderAprBps = RATE_BPS + 1;
        else if (leg == 1) w.minTenor = TENOR + 1 days;
        else if (leg == 2) w.maxTenor = RAIL_MAX - 1 days;
        else w.record = address(new MockPersistenceRecord(address(usdc), address(coll)));
        _setRow(w);
        uint256 m = AceFixtures.px(bound(humanWad, 1e18, 50e18), address(usdc), address(coll));
        _recordAt(m);
        MockPersistenceRecord(w.record).setMinPrice(m);
        assertFalse(ct.admitsExtension(_ext(loanId), ""), "a row naming another market consents to the extension");
        assertFalse(_refiKeeps(loanId), "a row naming another market keeps the refinance in the loan's");
    }

    /// @notice The leg is one record read, of the vault's own pair; a dark record refuses, as the refinance would.
    function test_TheLegReadsTheRecordOnce_AndADarkRecordRefuses() public {
        uint256 loanId = _loan();
        Extension memory e = _ext(loanId);
        uint256 m = record.minPrice(address(usdc), address(coll));
        _recordAt(0);
        assertFalse(ct.admitsExtension(e, ""), "a dark record consents");
        assertEq(PriceGrid.down(0), 0, "premise: a dark record prices no market");
        _recordAt(m);
        vm.expectCall(address(record), abi.encodeCall(IPersistenceRecord.minPrice, (address(usdc), address(coll))), 1);
        assertTrue(ct.admitsExtension(e, ""), "CONTROL: the opening record consents");
    }
}
