// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import {Constants} from "../../ace/hub/Constants.sol";
import {MarketParams} from "../../ace/hub/Types.sol";
import {BorrowRequest, Terms} from "../libraries/AceVaultFlows.sol";
import {RefinanceRequest} from "../../interfaces/IVaultTerms.sol";
import {CuratorTerms, CuratorTermsConfig, Listing} from "./CuratorTerms.sol";

/// @notice A banded product's deleverage dials, every market's, fixed at deploy.
struct BandDials {
    uint256 bandBps; // the margin over the trigger under which a crank may sell
    uint256 targetBps; // the margin a crank restores to
    uint256 stopBps; // the margin under which no crank sells and settlement owns the loan
    uint256 floorEpsBps; // how far under the record a crank sells, the keeper's pay; the door floor's discount too
    uint256 protocolBps; // the protocol's cut of a restoring crank, borrower-borne
}

/// @title BandedCuratorTerms
/// @notice `CuratorTerms` whose every market runs a deleverage band: the five dials ride in each market it builds, fixed at deploy.
/// @notice Like every recorded market, banded or not, it takes the debt at the record at both settle doors: the borrower's coverage absorbs a fall first.
/// @notice THE DOOR FLOOR's record arm sits eps under the record, the crank's own price, so a distressed pot floors at min(s, v (1 - eps)).
/// @dev The constructor refuses, by name and in genesis' order, every dial set genesis refuses, so each market it builds creates.
/// @dev Genesis is hub code and cannot be called from here, so its rails are restated; a market refused anyway would lend nothing, never misprice.
contract BandedCuratorTerms is CuratorTerms {
    error BandOff(); // a zero band: these terms are the banded product
    error EpsTooHigh(); // genesis' "deleverage eps too high"
    error BandOutOfBand(); // genesis' "deleverage band out of band"
    error TargetBelowBand(); // genesis' "deleverage target below band"
    error TargetTooHigh(); // genesis' "deleverage target too high"
    error StopOutOfBand(); // genesis' "deleverage stop out of band"
    error CutTooHigh(); // genesis' "deleverage cut too high"
    error DenominatorShort(); // genesis' "deleverage denominator": past the band floor and the least coverage it cannot fire, kept in its order
    error StopBelowSellmaxOnset(); // genesis' "stop below sellmax onset"
    error EpsZero(); // genesis' "deleverage eps zero"

    uint256 public immutable BAND_BPS;
    uint256 public immutable TARGET_BPS;
    uint256 public immutable STOP_BPS;
    uint256 public immutable FLOOR_EPS_BPS; // the crank's discount under the record, and the door floor's on its record arm
    uint256 public immutable PROTOCOL_BPS;

    /// @param c The terms' deploy config.
    /// @param listings The collaterals listed at deploy.
    /// @param d Every market's deleverage dials.
    constructor(CuratorTermsConfig memory c, Listing[] memory listings, BandDials memory d) CuratorTerms(c, listings) {
        checkDials(c.coverageWad, d);
        (BAND_BPS, TARGET_BPS, STOP_BPS, FLOOR_EPS_BPS, PROTOCOL_BPS) = (d.bandBps, d.targetBps, d.stopBps, d.floorEpsBps, d.protocolBps);
    }

    /// @notice Refuse, by name, a dial set genesis would refuse at coverage `coverageWad`, or one with no band.
    function checkDials(uint256 coverageWad, BandDials memory d) public pure {
        if (d.bandBps == 0) revert BandOff();
        if (d.floorEpsBps > Constants.MAX_DELEVERAGE_FLOOR_EPS_BPS) revert EpsTooHigh();
        if (d.bandBps < Constants.MIN_DELEVERAGE_BAND_BPS || d.bandBps >= 10_000) revert BandOutOfBand();
        if (d.targetBps <= d.bandBps) revert TargetBelowBand();
        if (d.targetBps >= 10_000) revert TargetTooHigh();
        if (d.stopBps == 0 || d.stopBps >= d.bandBps) revert StopOutOfBand();
        if (d.protocolBps > Constants.MAX_DELEVERAGE_PROTOCOL_BPS) revert CutTooHigh();
        uint256 sell = (coverageWad * (10_000 - d.floorEpsBps) / 10_000) * (10_000 - d.protocolBps) / 10_000; // truncated as genesis truncates
        if (sell + d.targetBps * 1e14 <= 1e18) revert DenominatorShort();
        if (d.stopBps * 1e14 + sell <= 1e18) revert StopBelowSellmaxOnset();
        if (d.floorEpsBps == 0) revert EpsZero();
    }

    /// @notice The base's market and draw, the market carrying the dials.
    function borrowTerms(address caller, BorrowRequest calldata r, bytes calldata data)
        public
        view
        virtual
        override
        returns (MarketParams memory mp, Terms memory t)
    {
        (mp, t) = super.borrowTerms(caller, r, data);
        _band(mp);
    }

    /// @notice The base's refinance market and draw, the market carrying the dials; the loan's own already does, so its id is kept.
    function refinanceTerms(address holder, uint256 loanId, RefinanceRequest calldata r, bytes calldata data)
        public
        view
        virtual
        override
        returns (MarketParams memory mp, Terms memory t)
    {
        (mp, t) = super.refinanceTerms(holder, loanId, r, data);
        _band(mp);
    }

    /// @dev Write the five dials onto `mp`.
    function _band(MarketParams memory mp) private view {
        (mp.deleverageBandBps, mp.deleverageTargetBps, mp.deleverageStopBps, mp.deleverageFloorEpsBps, mp.deleverageProtocolBps) =
        (BAND_BPS, TARGET_BPS, STOP_BPS, FLOOR_EPS_BPS, PROTOCOL_BPS);
    }

    /// @dev The door floor's record arm sits at the crank's price, eps under the record.
    function _saleDiscountBps(address) internal view override returns (uint256) {
        return FLOOR_EPS_BPS;
    }
}
