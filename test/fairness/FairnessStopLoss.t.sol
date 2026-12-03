// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {FairnessHarness} from "./FairnessHarness.sol";

/// @title FairnessStopLoss
/// @notice N1's two unrestricted guards: settlement at the record is a stop-loss, a forced sale of the debt's worth at the settle print.
/// @notice After it the lender bears any further fall, so a loan that avoids or defers its seizure pays the debt later, at whatever print then stands.
/// @notice The protective rows are restricted to paths that never fall after the earlier close; these two rows are not restricted at all.
/// @dev The constant-print family is where #933 and #944 lived; the identity row prices the stop-loss exactly on any path, falling ones included.
contract FairnessStopLossTest is FairnessHarness {
    /// @dev The keeper sliver on `debt`, floored at the funding price, as the hub sizes it.
    function _sliverOf(uint256 debt) internal view returns (uint256) {
        return FullMath.mulDiv(debt * BOUNTY, S, 10000 * par);
    }

    /// @dev The take on `claim` settled at `r`, the need where `r` is at or over the price.
    function _takeAt(uint256 claim, uint256 r) internal view returns (uint256) {
        return FullMath.mulDivRoundingUp(claim, S, r < par ? r : par);
    }

    /// @dev The print a close priced its take at: the record's, capped at the price; the price itself for a close past the grace on a dark record.
    function _priced(Outcome memory o) internal view returns (uint256) {
        if (o.dark || o.settlePx > par) return par;
        return o.settlePx;
    }

    /* ================================ the constant-print family ================================ */

    /// @dev A pair at one held print: par, then `bps` for three steps, `rb` acting after the first print.
    function _flatPair(Kind k, uint256 thetaBps, uint256 bps, Act act, uint256 amount, uint256 pledgeBps)
        internal
        returns (Outcome memory a, Outcome memory b)
    {
        Run memory ra = _baseRun(k, thetaBps, _dropTo(bps, 3));
        Run memory rb = _baseRun(k, thetaBps, _dropTo(bps, 3));
        (ra.noCranks, rb.noCranks) = (true, true);
        (rb.act, rb.actAt, rb.actAmount, rb.pledgeBps) = (act, 0, amount, pledgeBps);
        (a, b) = _pairOf(ra, rb);
    }

    /// forge-config: default.fuzz.runs = 128
    /// @notice UNRESTRICTED GUARD 1: on a held print every protective row holds for every recorded class, settlement alone, band on or off.
    /// @notice A repay, a stranger's repay, an add by the holder or a stranger, a bigger pledge: the borrower never worse, the lender never shorter.
    /// @dev The holder's own add is netted only where the baseline's lot covers its take: past that the add pays a shortfall limited liability left.
    function testFuzz_N1_ConstantPrint_EveryProtectiveRowHolds(uint256 kindSeed, uint256 thetaBps, uint256 bps, uint256 actSeed, uint256 sizeBps) public {
        Kind k = kindSeed % 2 == 0 ? Kind.BandOff : Kind.BandOn;
        thetaBps = bound(thetaBps, 3000, 9500);
        bps = bound(bps, 500, 15000);
        sizeBps = bound(sizeBps, 100, 8000);
        uint256 which = actSeed % 5;
        Act act = which == 0 ? Act.Repay : (which == 1 ? Act.StrangerRepay : (which == 2 ? Act.AddCollateral : (which == 3 ? Act.StrangerAdd : Act.None)));
        uint256 amount = which < 2 ? D * sizeBps / 10000 : FullMath.mulDiv(_units(D, thetaBps), sizeBps, 10000);
        (Outcome memory a, Outcome memory b) = _flatPair(k, thetaBps, bps, act, amount, which == 4 ? 10000 + sizeBps : 10000);
        if (act == Act.Repay) {
            assertGe(_wealth(b) + b.spent, _wealth(a), "F1.3a held print: the repay cost the borrower more than its face");
        } else if (act == Act.AddCollateral && a.owedUnits > 0) {
            assertGe(_wealthNetOfAdds(b) + 1, _wealth(a), "F1.7 held print: the add left the borrower worse off");
        } else if (act != Act.None && act != Act.AddCollateral) {
            assertGe(_wealth(b), _wealth(a), "F2.1a/F2.13 held print: the stranger left the borrower worse off");
        }
        assertLe(_shortfall(b, Mark.Settle), _shortfall(a, Mark.Settle), "held print: the protective act left the selling lender shorter");
        assertLe(_shortfall(b, Mark.End), _shortfall(a, Mark.End), "held print: the protective act left the holding lender shorter");
    }

    /* ================================ the exact identity ================================ */

    /// forge-config: default.fuzz.runs = 128
    /// @notice UNRESTRICTED GUARD 2, on any two-print path: the borrower who repays `R` and the one who does not differ by the stop-loss, exactly.
    /// @notice `W_A - (W_B + R) = e ((D - R) / r2 - D / r1) - e (sA - sB)`, each `r` the print its close priced at, the price past the grace on a dark record.
    /// @dev Up to two ceil atoms and two floors; the prints stay over `0.8 T`, so neither take reaches the lot and the identity is not clamped.
    function testFuzz_N1_TheStopLossIdentity_IsExact(uint256 kindSeed, uint256 thetaBps, uint256 repayBps, uint256 p1, uint256 p2, bool dark) public {
        Kind k = kindSeed % 2 == 0 ? Kind.BandOff : Kind.BandOn;
        thetaBps = bound(thetaBps, 3000, 9500);
        uint256 r = D * bound(repayBps, 100, 5000) / 10000;
        uint256[] memory path = new uint256[](2);
        (path[0], path[1]) = (bound(p1, thetaBps * 8 / 10, 15000), bound(p2, thetaBps * 8 / 10, 15000));
        Run memory ra = _baseRun(k, thetaBps, path);
        Run memory rb = _baseRun(k, thetaBps, path);
        (ra.noCranks, rb.noCranks, ra.darkAtTerm, rb.darkAtTerm) = (true, true, dark, dark);
        (rb.act, rb.actAt, rb.actAmount) = (Act.Repay, 0, r);
        (Outcome memory a, Outcome memory b) = _pairOf(ra, rb);
        (uint256 tA, uint256 tB) = (_takeAt(D, _priced(a)), _takeAt(D - r, _priced(b)));
        (uint256 sA, uint256 sB) = (_sliverOf(D), _sliverOf(D - r));
        assertEq(a.pot, tA, "fixture: the baseline's take is the debt at the print it closed at");
        assertEq(b.pot, tB, "fixture: the repaid loan's take is its debt at the print it closed at");
        uint256 e = a.endPx;
        int256 gap = int256(_wealth(a)) - int256(_wealth(b) + r);
        int256 expected = int256(FullMath.mulDiv(D - r, e, _priced(b))) - int256(FullMath.mulDiv(D, e, _priced(a))) - int256(_valueAt(sA - sB, e));
        assertApproxEqAbs(gap, expected, 2 * _valueAt(1, e) + 3, "N1: the borrower's gap from a repay is not the stop-loss identity");
    }
}
