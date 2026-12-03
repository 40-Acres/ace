// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {MarketParams} from "../../ace/hub/Types.sol";
import {BorrowRequest, Terms} from "../libraries/AceVaultFlows.sol";
import {HubLoanTerm} from "../../interfaces/HubLoanTerm.sol";
import {IAceVaultOps} from "../../interfaces/IAceVaultOps.sol";
import {Extension} from "../../interfaces/IRollPolicy.sol";
import {Lend, RefinanceRequest} from "../../interfaces/IVaultTerms.sol";
import {BandDials, BandedCuratorTerms} from "./BandedCuratorTerms.sol";
import {CuratorTermsConfig, Listing, Row} from "./CuratorTerms.sol";

/// @title StocksCuratorTerms
/// @notice `BandedCuratorTerms` for collateral that keeps market hours: no loan expires from Friday 20:00 to Monday 02:00 UTC.
/// @notice An open there refuses, an extension there is not consented to, and a refinance is judged at its successor's own expiry after the hub opens it.
/// @notice EVERY TENOR is a minute to under an hour, or exactly 7, 14, 21 or 28 days: at open, on any extension's new term, and after every lend.
/// @notice A request naming no tenor takes a week, and a top-up, which keeps its expiry, must leave the lesser of its tenor and a week of term.
contract StocksCuratorTerms is BandedCuratorTerms {
    error WeekendExpiry(); // the loan would expire between Friday 20:00 and Monday 02:00 UTC
    error TenorNotInSet(); // the tenor is neither a minute to under an hour nor 7, 14, 21 or 28 days
    error TermLeftTooShort(); // a top-up would leave less than the lesser of the loan's tenor and a week of term
    error WeekOffRail(); // the rail or a row leaves out a week, the tenor a request naming none takes

    bool public constant WEEKDAY_EXPIRY = true; // this class's mark: only stocks terms answer it
    uint256 public constant EXPIRY_BAND_START = 1 days + 20 hours; // Friday 20:00 UTC, in seconds from the epoch's Thursday 00:00
    uint256 public constant EXPIRY_BAND_LENGTH = 54 hours; // to Monday 02:00 UTC
    uint256 public constant SHORT_TENOR_MIN = 1 minutes; // the set's shortest tenor
    uint256 public constant SHORT_TENOR_CEILING = 1 hours; // a short tenor sits under this, so a loan of exactly an hour refuses
    uint256 public constant WEEKLY_TENOR_MAX = 28 days; // the set's longest tenor, its weeklies whole weeks up to it
    uint64 public constant DEFAULT_TENOR = 7 days; // what a request naming no tenor takes, and the top-up floor's cap

    /// @notice The rail must hold a week, the tenor a request naming none takes, and every row must too, or `WeekOffRail`.
    /// @param c The terms' deploy config.
    /// @param listings The collaterals listed at deploy.
    /// @param d Every market's deleverage dials.
    constructor(CuratorTermsConfig memory c, Listing[] memory listings, BandDials memory d) BandedCuratorTerms(c, listings, d) {
        if (c.minTenor > DEFAULT_TENOR || c.maxTenor < DEFAULT_TENOR) revert WeekOffRail();
    }

    /// @notice Whether `expiry` falls from Friday 20:00 to Monday 02:00 UTC, an expiry these terms refuse.
    /// @dev HAND-ROLLED: solady's `DateTimeLib.weekday` answers the day alone, and the band needs the second of the week.
    function weekendExpiry(uint256 expiry) public pure returns (bool) {
        return (expiry + 7 days - EXPIRY_BAND_START) % 7 days < EXPIRY_BAND_LENGTH;
    }

    /// @notice Whether `tenor` is in the set: a minute to under an hour, or exactly 7, 14, 21 or 28 days.
    function tenorAllowed(uint256 tenor) public pure returns (bool) {
        if (tenor >= SHORT_TENOR_MIN && tenor < SHORT_TENOR_CEILING) return true;
        return tenor % DEFAULT_TENOR == 0 && tenor != 0 && tenor <= WEEKLY_TENOR_MAX;
    }

    /// @notice The banded market and draw, an unnamed tenor a week; an off-set tenor refuses `TenorNotInSet`, a weekend expiry `WeekendExpiry`.
    function borrowTerms(address caller, BorrowRequest calldata r, bytes calldata data) public view override returns (MarketParams memory mp, Terms memory t) {
        (mp, t) = super.borrowTerms(caller, r, data);
        if (r.tenor == 0) t.tenor = DEFAULT_TENOR;
        if (!tenorAllowed(t.tenor)) revert TenorNotInSet();
        if (weekendExpiry(block.timestamp + t.tenor)) revert WeekendExpiry();
    }

    /// @notice The banded refinance market and draw, an unnamed tenor a week, never refused here: every top-up asks with none and keeps its term.
    function refinanceTerms(address holder, uint256 loanId, RefinanceRequest calldata r, bytes calldata data)
        public
        view
        override
        returns (MarketParams memory mp, Terms memory t)
    {
        (mp, t) = super.refinanceTerms(holder, loanId, r, data);
        if (r.tenor == 0) t.tenor = DEFAULT_TENOR;
    }

    /// @notice The base's consent, and none to an extension or a claim's reuse whose new expiry is a weekend one or whose new term is off the set.
    /// @dev The new term is the new expiry less now: an extension's is the loan's own tenor, a direct hub refinance reusing the claim its asked one.
    function admitsExtension(Extension calldata e, bytes calldata data) public view override returns (bool) {
        return !weekendExpiry(e.newExpiry) && e.newExpiry > block.timestamp && tenorAllowed(e.newExpiry - block.timestamp) && super.admitsExtension(e, data);
    }

    /// @dev The base's row checks, and a row must hold a week, or every open naming no tenor on it would refuse.
    function _checkRow(address collateral, Row memory row) internal view override {
        super._checkRow(collateral, row);
        if (row.minTenor > DEFAULT_TENOR || row.maxTenor < DEFAULT_TENOR) revert WeekOffRail();
    }

    /// @dev After every lend, the loan's term as the hub wrote it: an expiry in the band refuses `WeekendExpiry`, a tenor off the set `TenorNotInSet`.
    /// @dev A top-up, which keeps its expiry, must leave the lesser of its tenor and a week; a new or extended loan leaves its whole tenor.
    /// @dev The refinance answer cannot judge these, since a top-up asks the same answer as a refinance; here each reads its own loan.
    function _productAfterLend(Lend, MarketParams calldata, uint256 loanId, address, bytes calldata) internal view override {
        (, uint64 tenor, uint64 expiry) = HubLoanTerm.decode(IAceVaultOps(ACE).extsload(HubLoanTerm.slot(loanId)));
        if (weekendExpiry(expiry)) revert WeekendExpiry();
        if (!tenorAllowed(tenor)) revert TenorNotInSet();
        if (expiry < block.timestamp + Math.min(tenor, DEFAULT_TENOR)) revert TermLeftTooShort();
    }
}
