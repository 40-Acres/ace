// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import {FairnessHarness} from "./FairnessHarness.sol";

/// @title FairnessPayoutOrder
/// @notice Family F6, payout order: at a settlement the borrower is credited units only if the lender's take covers the debt at the settle print.
/// @notice One run, one settlement, checked against the debt: a rule wrong on every path never shows up as a difference between two runs.
/// @dev The mark is the record's print at the close; the one ruled exception, a record still dark past the grace, takes the need and is not rowed here.
contract FairnessPayoutOrderTest is FairnessHarness {
    /// @dev One settlement of a `D` loan in class `k` at `thetaBps`: par, then `bps` held, settled where the keeper settles it.
    function _settleOnce(Kind k, uint256 thetaBps, uint256 bps) internal returns (Outcome memory o) {
        uint256 snap = vm.snapshotState();
        o = _runFor(_baseRun(k, thetaBps, _dropTo(bps, 2)));
        vm.revertToState(snap);
    }

    /// @dev The door grid at one trigger: a print under it seizes in the term; one between it and par, and one over par, settle at expiry.
    function _assertPaysTheLenderFirstAtEveryDoor(Kind k, string memory class) internal {
        uint256[3] memory thetas = [uint256(4500), 6500, 9000];
        for (uint256 i; i < 3; ++i) {
            uint256 theta = thetas[i];
            Outcome memory seized = _settleOnce(k, theta, theta - 100);
            assertTrue(seized.finalized, string.concat(class, ": fixture: the print under the trigger seizes in the term"));
            assertGt(seized.owedUnits, 0, string.concat(class, ": fixture: the in-term seizure credits the borrower a residual"));
            assertTrue(_paysTheLenderFirst(seized), string.concat(class, ": F6: finalize paid the borrower while the lender was short"));
            Outcome memory under = _settleOnce(k, theta, (theta + 10000) / 2);
            assertFalse(under.finalized, string.concat(class, ": fixture: a print over the trigger reaches expiry"));
            assertGt(under.owedUnits, 0, string.concat(class, ": fixture: the close under the price credits the borrower a residual"));
            assertTrue(_paysTheLenderFirst(under), string.concat(class, ": F6: forceClose under the price paid the borrower while the lender was short"));
            Outcome memory over = _settleOnce(k, theta, 11000);
            assertFalse(over.finalized, string.concat(class, ": fixture: a print over the price reaches expiry"));
            assertTrue(_paysTheLenderFirst(over), string.concat(class, ": F6: forceClose over the price paid the borrower while the lender was short"));
        }
    }

    /// @notice F6.1, band on: finalize in the term and forceClose under and over the price, at 45%, 65% and 90% triggers.
    function test_F6_1_BandOn_TheBorrowerIsPaidOnlyAfterTheLender() public {
        _assertPaysTheLenderFirstAtEveryDoor(Kind.BandOn, "band on");
        _assertPaysTheLenderFirstAtEveryDoor(Kind.BandOnNoCut, "band on, no cut");
    }

    /// @notice F6.2, band off: the same grid, once band off takes the debt at the record as band on does.
    function test_F6_2_BandOff_TheBorrowerIsPaidOnlyAfterTheLender() public {
        if (!FIXED_1000) return;
        _assertPaysTheLenderFirstAtEveryDoor(Kind.BandOff, "band off");
    }

    /// forge-config: default.fuzz.runs = 64
    /// @notice F6 over every recorded class, any trigger and two prints, cranked where the band is on: the borrower is paid only after the lender.
    function testFuzz_F6_RecordedClasses_TheBorrowerIsPaidOnlyAfterTheLender(uint256 kindSeed, uint256 thetaBps, uint256 p1, uint256 p2) public {
        Kind k = kindSeed % 3 == 0 ? Kind.BandOn : (kindSeed % 3 == 1 ? Kind.BandOnNoCut : Kind.BandOff);
        if (k == Kind.BandOff && !FIXED_1000) return;
        thetaBps = bound(thetaBps, 3000, 9500);
        uint256[] memory path = new uint256[](2);
        (path[0], path[1]) = (bound(p1, 500, 15000), bound(p2, 500, 15000));
        Outcome memory o = _runFor(_baseRun(k, thetaBps, path));
        assertTrue(_paysTheLenderFirst(o), "F6: the borrower was credited units while the lender was short at the settle print");
    }
}
