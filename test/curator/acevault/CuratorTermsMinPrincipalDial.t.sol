// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import {MarketParams} from "../../../src/ace/hub/Types.sol";
import {Constants} from "../../../src/ace/hub/Constants.sol";
import {LoanMath} from "../../../src/ace/hub/libraries/LoanMath.sol";
import {BelowMinPrincipal, BelowDebtFloor} from "../../../src/ace/hub/Borrower.sol";
import {CuratorTerms, CuratorTermsConfig, Listing} from "../../../src/vault/curated/CuratorTerms.sol";
import {RefinanceRequest} from "../../../src/interfaces/IVaultTerms.sol";
import {CuratedVaults} from "../../utils/CuratedVaults.sol";
import {AceVaultRig} from "./AceVaultRig.sol";

/// @notice The curated terms' smallest loan is settable by SETTINGS alone, a timelocked wallet the deploy names; the terms keep no timelock of their own.
/// @notice A market keeps the figure it opened with; a borrow, or a refinance out of its own market, takes the live one.
contract CuratorTermsMinPrincipalDialTest is AceVaultRig {
    event SetMinPrincipal(uint256 minPrincipal);

    uint256 internal constant LOWER = 5e6;
    uint256 internal constant HIGHER = 20e6;
    address internal constant SETTINGS = CuratedVaults.SETTINGS;

    function _set(uint256 value) internal {
        CuratorTerms t = _terms(vault);
        vm.prank(SETTINGS);
        t.setMinPrincipal(value);
    }

    /// @notice The dial starts at the deploy's figure, and the terms name the deploy's setter.
    function test_StartsAtTheDeployFigure() public view {
        CuratorTerms t = _terms(vault);
        assertEq(t.minPrincipal(), MIN_PRINCIPAL, "the deploy's figure");
        assertEq(t.SETTINGS(), SETTINGS, "the deploy's setter");
    }

    /// @notice SETTINGS sets it at once, a cut and a raise alike, each announced.
    function test_SettingsSetsItAtOnce() public {
        CuratorTerms t = _terms(vault);
        vm.expectEmit(address(t));
        emit SetMinPrincipal(LOWER);
        _set(LOWER);
        assertEq(t.minPrincipal(), LOWER, "the cut is live in the same block");
        vm.expectEmit(address(t));
        emit SetMinPrincipal(HIGHER);
        _set(HIGHER);
        assertEq(t.minPrincipal(), HIGHER, "the raise is live in the same block");
    }

    /// @notice Nobody else sets it: not the curator, not the guardian, not a stranger.
    function test_OnlySettingsSetsIt() public {
        CuratorTerms t = _terms(vault);
        address[3] memory others = [curator, guardian, stranger];
        for (uint256 i; i < others.length; i++) {
            vm.prank(others[i]);
            vm.expectRevert(CuratorTerms.NotSettings.selector);
            t.setMinPrincipal(LOWER);
        }
        assertEq(t.minPrincipal(), MIN_PRINCIPAL, "unchanged");
    }

    /// @notice Terms deployed with no setter keep the deploy's figure for life: every caller is refused.
    function test_AZeroSetterFixesItForLife() public {
        CuratorTermsConfig memory c = CuratedVaults.termsConfig(address(vault), _cfg(), _curated());
        c.settings = address(0);
        Listing[] memory none = new Listing[](0);
        CuratorTerms t = new CuratorTerms(c, none);
        assertEq(t.SETTINGS(), address(0), "premise: no setter");
        address[3] memory callers = [curator, guardian, SETTINGS];
        for (uint256 i; i < callers.length; i++) {
            vm.prank(callers[i]);
            vm.expectRevert(CuratorTerms.NotSettings.selector);
            t.setMinPrincipal(LOWER);
        }
        assertEq(t.minPrincipal(), MIN_PRINCIPAL, "the deploy's figure stands");
    }

    /// @notice A set meets the deploy's rails: two atoms and a uint128's width are admitted, one atom and one past the width refused.
    function test_ASetMeetsTheDeployRails() public {
        CuratorTerms t = _terms(vault);
        vm.startPrank(SETTINGS);
        vm.expectRevert(CuratorTerms.BadTerms.selector);
        t.setMinPrincipal(1);
        vm.expectRevert(CuratorTerms.BadTerms.selector);
        t.setMinPrincipal(uint256(type(uint128).max) + 1);
        vm.expectRevert(CuratorTerms.BadTerms.selector);
        t.setMinPrincipal(0);
        t.setMinPrincipal(2);
        assertEq(t.minPrincipal(), 2, "two atoms are admitted");
        t.setMinPrincipal(type(uint128).max);
        assertEq(t.minPrincipal(), type(uint128).max, "the widest is admitted");
        vm.stopPrank();
    }

    /// @notice After a cut a borrow at the new smallest loan opens, in a market carrying it; before the cut that borrow is refused.
    function test_ACutOpensSmallerLoans() public {
        coll.mint(bob, UNITS);
        vm.startPrank(bob);
        coll.approve(address(vault), UNITS);
        vm.expectRevert(BelowMinPrincipal.selector);
        vault.borrow(_req(UNITS, LOWER, MIN_TENOR), "", "");
        vm.stopPrank();
        _set(LOWER);
        uint256 loanId = _borrowAs(bob, UNITS, LOWER, MIN_TENOR);
        assertEq(read.loan(loanId).debt, LOWER, "a loan at the new smallest opened");
        assertEq(_mp(loanId).minPrincipal, LOWER, "its market carries the new figure");
    }

    /// @notice After a raise a borrow under the new figure is refused, one at it opens.
    function test_ARaiseRefusesSmallerLoans() public {
        _set(HIGHER);
        coll.mint(bob, UNITS);
        vm.startPrank(bob);
        coll.approve(address(vault), UNITS);
        vm.expectRevert(BelowMinPrincipal.selector);
        vault.borrow(_req(UNITS, HIGHER - 1, MIN_TENOR), "", "");
        vm.stopPrank();
        uint256 loanId = _borrowAs(bob, UNITS, HIGHER, MIN_TENOR);
        assertEq(_mp(loanId).minPrincipal, HIGHER, "its market carries the raised figure");
    }

    /// @notice A live loan keeps its own market across a raise: its extension stays there at the old figure, while a new borrow opens in another.
    function test_ALiveLoanKeepsItsMarketAcrossAChange() public {
        uint256 loanId = _borrow(MIN_TENOR);
        bytes32 before = _mid(loanId);
        _set(HIGHER);
        _toWindow(loanId);
        (bool ok, bytes4 why, uint256 fee) = ace.tryExtend(loanId, 0, "", borrower);
        assertTrue(ok, string.concat("the extension refused: ", vm.toString(abi.encodePacked(why))));
        usdc.mint(borrower, fee);
        vm.startPrank(borrower);
        usdc.approve(address(ace), fee);
        ace.extend(loanId, 0, "");
        vm.stopPrank();
        assertEq(_mid(loanId), before, "the extension kept the loan's market");
        assertEq(_mp(loanId).minPrincipal, MIN_PRINCIPAL, "at the old figure");
        uint256 fresh = _borrowAs(bob, UNITS, PRINCIPAL, MIN_TENOR);
        MarketParams memory mp = _mp(fresh);
        assertEq(mp.minPrincipal, HIGHER, "a new borrow takes the new figure");
        assertTrue(_mid(fresh) != before, "in a market of its own");
    }

    /// @dev A refinance of `loanId` asking `principal`, the terms' answer read as a view.
    function _refiMarket(uint256 loanId, uint256 principal) internal view returns (MarketParams memory mp) {
        RefinanceRequest memory r = RefinanceRequest(address(coll), principal, 0, 0, 0, 0, 0, borrower);
        (mp,) = _terms(vault).refinanceTerms(borrower, loanId, r, "");
    }

    /// @notice After a cut a refinance the row still admits keeps the loan's own market, at the old, larger figure.
    function test_ARefinanceKeepingItsMarketKeepsTheOldFigure() public {
        uint256 loanId = _borrow(MIN_TENOR);
        _set(LOWER);
        MarketParams memory mp = _refiMarket(loanId, PRINCIPAL);
        assertEq(keccak256(abi.encode(mp)), _mid(loanId), "the refinance keeps the loan's market");
        assertEq(mp.minPrincipal, MIN_PRINCIPAL, "at the figure it opened with");
    }

    /// @notice After a raise a refinance out of its market, the record under the loan's price, lands in today's market at the new figure.
    function test_ARefinanceOutOfItsMarketTakesTheNewFigure() public {
        uint256 loanId = _borrow(MIN_TENOR);
        _set(HIGHER);
        record.setMinPrice(record.minPrice(address(usdc), address(coll)) / 2);
        MarketParams memory mp = _refiMarket(loanId, PRINCIPAL);
        assertTrue(keccak256(abi.encode(mp)) != _mid(loanId), "premise: the refinance leaves the loan's market");
        assertEq(mp.minPrincipal, HIGHER, "today's market carries the raised figure");
    }

    /// @notice A row submitted after a change is checked against the live figure, as a listed row is against the deploy's.
    function test_ARowAfterAChangeStillLists() public {
        _set(LOWER);
        CuratorTerms t = _terms(vault);
        vm.prank(curator);
        t.submitCollateral(address(coll), _row(address(record)));
        (, uint64 validAt) = t.pendingRowOf(address(coll));
        assertGt(validAt, 0, "the row is pending under the new figure");
    }

    /// @notice The deploy announces its figure as a set does, from the terms' own address, so the events alone carry every figure the terms held.
    function test_TheDeployAnnouncesItsFigure() public {
        CuratorTermsConfig memory c = CuratedVaults.termsConfig(address(vault), _cfg(), _curated());
        c.minPrincipal = LOWER;
        address next = vm.computeCreateAddress(address(this), vm.getNonce(address(this)));
        vm.expectEmit(next);
        emit SetMinPrincipal(LOWER);
        CuratorTerms t = new CuratorTerms(c, new Listing[](0));
        assertEq(address(t), next, "premise: the announcing address is the terms'");
        assertEq(t.minPrincipal(), LOWER, "the announced figure is the stored one");
    }

    /// @notice A caller who is not SETTINGS is refused as such before any rail is read, whatever figure it names.
    function test_AStrangerIsRefusedBeforeTheRails() public {
        CuratorTerms t = _terms(vault);
        uint256[3] memory bad = [uint256(0), 1, uint256(type(uint128).max) + 1];
        for (uint256 i; i < bad.length; i++) {
            vm.prank(stranger);
            vm.expectRevert(CuratorTerms.NotSettings.selector);
            t.setMinPrincipal(bad[i]);
        }
    }

    /// @notice Any caller but SETTINGS, naming any figure, is refused NotSettings and moves nothing.
    function testFuzz_OnlySettingsSetsIt(address caller, uint256 value) public {
        vm.assume(caller != SETTINGS);
        CuratorTerms t = _terms(vault);
        vm.prank(caller);
        vm.expectRevert(CuratorTerms.NotSettings.selector);
        t.setMinPrincipal(value);
        assertEq(t.minPrincipal(), MIN_PRINCIPAL, "unchanged");
    }

    /// @notice Any figure inside the rails lands exactly and is announced, and the market the terms build next carries it.
    function testFuzz_ASetInsideTheRailsLandsExactly(uint256 value) public {
        value = bound(value, 2, type(uint128).max);
        CuratorTerms t = _terms(vault);
        vm.expectEmit(address(t));
        emit SetMinPrincipal(value);
        _set(value);
        assertEq(t.minPrincipal(), value, "the figure lands exactly");
        (MarketParams memory mp,) = t.borrowTerms(bob, _req(UNITS, value, MIN_TENOR), "");
        assertEq(mp.minPrincipal, value, "the next market carries it");
    }

    /// @notice Any figure under two atoms or past a uint128 is refused BadTerms, and the live figure stands.
    function testFuzz_ASetOutsideTheRailsIsRefused(uint256 value, bool high) public {
        value = high ? bound(value, uint256(type(uint128).max) + 1, type(uint256).max) : bound(value, 0, 1);
        CuratorTerms t = _terms(vault);
        vm.prank(SETTINGS);
        vm.expectRevert(CuratorTerms.BadTerms.selector);
        t.setMinPrincipal(value);
        assertEq(t.minPrincipal(), MIN_PRINCIPAL, "the live figure stands");
    }

    /// @notice A raise then a cut move no open market: the loan keeps its market, its figure and the repay floor it opened with.
    function test_ASetMovesNoOpenMarket() public {
        uint256 loanId = _borrow(MIN_TENOR);
        bytes32 id = _mid(loanId);
        _set(HIGHER);
        _set(LOWER);
        assertEq(_mid(loanId), id, "the loan's market is unmoved");
        assertEq(_mp(loanId).minPrincipal, MIN_PRINCIPAL, "its figure is the one it opened with");
        uint256 debt = read.loan(loanId).debt;
        uint256 floor = MIN_PRINCIPAL / 2;
        assertGt(floor - 1, LOWER / 2, "premise: one under the old floor clears the new one");
        usdc.mint(borrower, debt);
        vm.startPrank(borrower);
        usdc.approve(address(ace), debt);
        vm.expectRevert(BelowDebtFloor.selector);
        ace.repay(loanId, debt - (floor - 1));
        ace.repay(loanId, debt - floor);
        vm.stopPrank();
        assertEq(read.loan(loanId).debt, floor, "a repay to the old floor lands");
    }

    /// @notice A figure set back to the old one builds the old market again: the figure is the only part of a market a set moves.
    function test_AFigureSetBackRejoinsTheOldMarket() public {
        uint256 loanId = _borrow(MIN_TENOR);
        _set(HIGHER);
        _set(MIN_PRINCIPAL);
        uint256 fresh = _borrowAs(bob, UNITS, PRINCIPAL, MIN_TENOR);
        assertEq(_mid(fresh), _mid(loanId), "the old market is rejoined");
    }

    /// @notice The row's fee rail reads the live figure, yet no admitted figure trips it: a fundable fee is at most a quarter of any figure of two or more.
    function testFuzz_TheRowFeeRailCannotTripAtAnAdmittedFigure(uint256 figure, uint256 apr, uint64 tenor) public pure {
        figure = bound(figure, 2, type(uint128).max);
        apr = bound(apr, Constants.MIN_LENDER_APR_BPS, type(uint16).max);
        tenor = uint64(bound(tenor, 1, 365 days));
        vm.assume(LoanMath.feeFundable(apr, tenor));
        assertLt(LoanMath.originationFee(figure, tenor, apr), figure, "a fundable fee stays under the figure");
    }

    /// @notice At two atoms, the floor the rails admit, the longest fundable term at the top rate still leaves a fee of one atom.
    function test_TheRowFeeRailAtTheSmallestAdmittedFigure() public pure {
        uint64 tenor = 365 days;
        uint256 apr = Constants.MAX_FEE_SHARE_BPS * 10_000 / (10_000 + Constants.MAX_PROTOCOL_SHARE_BPS);
        assertTrue(LoanMath.feeFundable(apr, tenor), "premise: the top fundable rate for a year");
        assertFalse(LoanMath.feeFundable(apr + 1, tenor), "premise: one bp more is unfundable");
        assertEq(LoanMath.originationFee(2, tenor, apr), 1, "a two-atom loan pays one atom");
    }
}
