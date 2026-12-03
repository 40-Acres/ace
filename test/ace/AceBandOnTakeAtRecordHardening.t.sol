// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {FairnessHarness} from "../fairness/FairnessHarness.sol";
import {NoRecordPrice, RecordUnreadable} from "../../src/ace/hub/Borrower.sol";
import {NotSettleable} from "../../src/ace/hub/Settlement.sol";
import {AceLens} from "../../src/ace/lens/AceLens.sol";
import {MarketState, OpenBounds} from "../../src/ace/hub/Types.sol";
import {HubLoanTerm} from "../../src/interfaces/HubLoanTerm.sol";
import {AceVaultFlows} from "../../src/vault/libraries/AceVaultFlows.sol";

/// @title AceBandOnTakeAtRecordHardening
/// @notice Hardening rows for the recorded take at the record (#944, #945, #1000): exact ceil bounds, the vault skip by selector, the lens's dark reads.
/// @notice And the lender as its own keeper at the stop edge, its lift fuzzed down to one atom.
contract AceBandOnTakeAtRecordHardeningTest is FairnessHarness {
    uint256 internal constant GRACE = 3 days;
    uint256 internal constant EPS_BPS = 100; // the rig's keeper discount
    uint256 internal constant CUT_BPS = 500; // the rig's protocol cut on a restore

    function _openAt(bytes32 mid, uint256 thetaBps) internal returns (uint256 loanId) {
        _deposit(mid, alice, 2 * D);
        _budget();
        loanId = _openRun(mid, _baseRun(Kind.BandOn, thetaBps, _flatAt(10000, 1)));
    }

    function _sliver(uint256 debt) internal view returns (uint256) {
        return FullMath.mulDiv(debt * BOUNTY, S, 10000 * par);
    }

    function _need(uint256 claim) internal view returns (uint256) {
        return FullMath.mulDivRoundingUp(claim, S, par);
    }

    /// @dev The ceil, characterised without the hub's helper: the least `t` with `t * ps >= claim * S`.
    function _assertIsTheCeilAt(uint256 t, uint256 claim, uint256 ps, string memory where) internal pure {
        assertTrue(FullMath.mulDiv(t, ps, S) >= claim, string.concat(where, ": the take is worth less than the debt at the record"));
        assertTrue(FullMath.mulDiv(t - 1, ps, S) < claim, string.concat(where, ": one atom less still covers the debt: the take overshoots"));
    }

    /* ================================ the take, exactly ================================ */

    /// forge-config: default.fuzz.runs = 64
    /// @notice In the term, ps under P: the take is EXACTLY the least lot worth the debt at the record, so a round-down or an extra atom fails.
    /// @notice And it sits strictly under the coverage line at that record.
    function testFuzz_InTerm_TheTakeIsTheExactCeilAtTheRecord(uint256 thetaBps, uint256 printBps) public {
        thetaBps = bound(thetaBps, 3000, 9000);
        printBps = bound(printBps, 500, thetaBps - 1);
        uint256 loanId = _openAt(id, thetaBps);
        _warpBy(STEP);
        _printBps(printBps);
        uint256 lot = read.loan(loanId).collateralUnits;
        vm.prank(keeper);
        ace.finalize(loanId);
        uint256 pot = read.invPotOf(id, loanId);
        uint256 ps = _pxOf(printBps);
        uint256 room = lot - _sliver(D);
        uint256 ceilAt = FullMath.mulDivRoundingUp(D, S, ps);
        if (ceilAt <= room) _assertIsTheCeilAt(pot, D, ps, "in term");
        else assertEq(pot, room, "past the lot the take is the lot less the sliver");
        assertGe(pot, _need(D) < room ? _need(D) : room, "never under the need where the lot allows");
        assertLt(pot, FullMath.mulDivRoundingUp(K * D, S, ps * 1e18) + 1, "strictly under the coverage line at the record");
        assertEq(read.unitsOwedOf(loanId, borrower), lot - _sliver(D) - pot, "the borrower is credited the lot less the sliver and the take");
    }

    /// forge-config: default.fuzz.runs = 64
    /// @notice At expiry, any record from 5% to 150% of par: the take is the ceil at the record under P, the need over it, the lot past the sliver at most.
    function testFuzz_AtExpiry_TheTakeIsTheCeilUnderPAndTheNeedOverIt(uint256 printBps) public {
        printBps = bound(printBps, 500, 15000);
        uint256 loanId = _openAt(id, 6500);
        _warpBy(STEP);
        _printBps(printBps);
        uint256 lot = read.loan(loanId).collateralUnits;
        _warpAtLeastTo(read.loan(loanId).expiry);
        vm.prank(keeper);
        ace.forceClose(loanId);
        uint256 pot = read.invPotOf(id, loanId);
        uint256 ps = _pxOf(printBps);
        uint256 room = lot - _sliver(D);
        uint256 ceilAt = FullMath.mulDivRoundingUp(D, S, ps);
        if (ps >= par) {
            assertEq(pot, _need(D), "at or over the price the need binds");
        } else if (ceilAt <= room) {
            _assertIsTheCeilAt(pot, D, ps, "at expiry");
            assertGe(pot, _need(D), "under the price the debt at the record is at least the need");
        } else {
            assertEq(pot, room, "past the lot the take is the lot less the sliver");
        }
    }

    /// @notice One atom over the price still takes the need, one atom under takes more: the need floor binds on the right side of P.
    function test_AtExpiry_OneAtomEitherSideOfThePrice() public {
        uint256 loanId = _openAt(id, 6500);
        _warpAtLeastTo(read.loan(loanId).expiry);
        uint256 snap = vm.snapshotState();
        rec.setMinPrice(par + 1);
        vm.prank(keeper);
        ace.forceClose(loanId);
        assertEq(read.invPotOf(id, loanId), _need(D), "one atom over the price takes the need");
        vm.revertToState(snap);
        rec.setMinPrice(par - 1);
        vm.prank(keeper);
        ace.forceClose(loanId);
        uint256 under = FullMath.mulDivRoundingUp(D, S, par - 1);
        assertEq(read.invPotOf(id, loanId), under, "one atom under the price takes the ceil there");
        assertGe(under, _need(D), "PREMISE: the ceil one atom under is at least the need");
    }

    /* ================================ the lender as its own keeper ================================ */

    struct Kept {
        uint256 lenderWealth;
        uint256 debtAtClose;
        uint256 sold;
        uint256 paid; // what the keeper paid for what it bought
    }

    /// @dev One stop-edge run: a band-on loan at 65% under a print exactly at its stop level, `x` repaid by the lender, one crank, settled at expiry.
    function _keptRun(Kind k, uint256 x) internal returns (Kept memory r, uint256 edge) {
        Outcome memory o;
        o.mid = _mid(k);
        _deposit(o.mid, alice, 2 * D);
        _budget();
        o.loanId = _openRun(o.mid, _baseRun(k, 6500, _flatAt(10000, 1)));
        _warpBy(STEP);
        edge = FullMath.mulDivRoundingUp(read.triggerPrice(o.loanId), 1e18, 1e18 - 1000 * 1e14);
        rec.setBandPrice(edge);
        rec.setMinPrice(edge);
        if (x != 0) {
            _repayFrom(alice, o.loanId, x);
            o.lenderMinted = x;
        }
        try ace.deleverage(o.loanId, 0, "") returns (uint256 u, uint256 out) {
            (r.sold, r.paid) = (u, out);
        } catch {}
        o.endPx = edge;
        if (!_closed(o.loanId)) _closeAtTerm(o);
        _tallyOf(o);
        (r.lenderWealth, r.debtAtClose) = (_lenderWealth(o), o.debtAtClose);
    }

    /// forge-config: default.fuzz.runs = 64
    /// @notice The market lender repays `x` of its own stopped loan, down to one atom, and cranks it itself.
    /// @notice Its net, its wealth plus the crank's eps, never passes `M eps / ((1-eps)(1-cut)) - x`: at no cut, `M eps / (1-eps) - x`.
    function testFuzz_StopEdge_LenderAsItsOwnKeeper_NetsAtMostTheEpsLessItsFace(uint256 x, bool noCut) public {
        x = bound(x, 1, D / 20);
        Kind k = noCut ? Kind.BandOnNoCut : Kind.BandOn;
        uint256 snap = vm.snapshotState();
        (Kept memory a,) = _keptRun(k, 0);
        vm.revertToState(snap);
        (Kept memory b, uint256 edge) = _keptRun(k, x);
        vm.revertToState(snap);
        assertEq(a.sold, 0, "fixture: at the stop edge the baseline is stopped");
        assertGt(b.sold, 0, "fixture: the lift, however small, admits the crank");
        uint256 gain = _valueAt(b.sold, edge) - b.paid;
        uint256 melt = a.debtAtClose - b.debtAtClose - x;
        uint256 cutBps = noCut ? 0 : CUT_BPS;
        uint256 epsBound = FullMath.mulDiv(melt, EPS_BPS * 1e8, (10000 - EPS_BPS) * (10000 - cutBps) * 10000) + 2;
        assertLe(gain, epsBound, "the keeper's take passed the eps on the melt");
        assertLe(b.lenderWealth + gain + x, a.lenderWealth + epsBound + 2, "the lender as its own keeper netted more than the eps less its face");
    }

    /* ================================ the vault skip, by selector ================================ */

    /// @notice A vault batch skips a recorded loan whose record REVERTS (`RecordUnreadable`), band on or off, not only one answering zero.
    function test_AVaultBatch_SkipsAnUnreadableRecord() public {
        uint256 a = _openAt(recordless, 6500);
        uint256 b = _openAt(id, 6500);
        uint256 c = _openAt(bandOff, 6500);
        _warpAtLeastTo(read.loan(b).expiry);
        rec.setSick(true);
        vm.expectRevert(RecordUnreadable.selector);
        ace.forceClose(b);
        vm.expectRevert(RecordUnreadable.selector);
        ace.forceClose(c);
        uint256[] memory ids = new uint256[](3);
        (ids[0], ids[1], ids[2]) = (b, a, c);
        new HardeningEndLoanBatch().endAll(address(ace), ids);
        assertTrue(_closed(a), "the recordless loan ended");
        assertFalse(_closed(b), "the unreadable band-on loan was skipped");
        assertFalse(_closed(c), "the unreadable band-off loan was skipped");
    }

    /// @notice A vault batch whose limit starves a band-on loan's price read skips it (`RecordGasShort`) rather than reverting the batch.
    function test_AVaultBatch_SkipsAGasShortRecordRead() public {
        uint256 b = _openAt(id, 6500);
        _warpAtLeastTo(read.loan(b).expiry);
        HardeningEndLoanBatch batch = new HardeningEndLoanBatch();
        uint256[] memory ids = new uint256[](1);
        ids[0] = b;
        bool skipped;
        for (uint256 g = 100_000; g <= 400_000 && !skipped; g += 5_000) {
            uint256 snap = vm.snapshotState();
            (bool ok,) = address(batch).call{gas: g}(abi.encodeCall(batch.endAll, (address(ace), ids)));
            skipped = ok && !_closed(b);
            vm.revertToState(snap);
        }
        assertTrue(skipped, "no limit let the batch return with the starved loan skipped: RecordGasShort bubbled");
        batch.endAll(address(ace), ids);
        assertTrue(_closed(b), "with gas enough the same batch ends it at the live record");
    }

    /// @notice The skip is by selector: any other refusal still bubbles, so a loan not yet settleable reverts the batch.
    function test_AVaultBatch_StillBubblesAnUnrelatedRefusal() public {
        uint256 b = _openAt(id, 6500);
        uint256[] memory ids = new uint256[](1);
        ids[0] = b;
        HardeningEndLoanBatch batch = new HardeningEndLoanBatch();
        vm.expectRevert(NotSettleable.selector);
        batch.endAll(address(ace), ids);
    }

    /* ================================ the lens's dark reads ================================ */

    /// @notice A reverting price inside the term: the lens reverts `RecordUnreadable` where `finalize` does, never answers false.
    function test_Lens_Settleable_UnreadableInTheTerm_RevertsAsFinalizeDoes() public {
        AceLens lens = new AceLens(address(ace));
        uint256 loanId = _openAt(id, 6500);
        _warpBy(STEP);
        _printBps(6400);
        rec.setSick(true);
        vm.expectRevert(RecordUnreadable.selector);
        lens.settleable(loanId);
        vm.prank(keeper);
        vm.expectRevert(RecordUnreadable.selector);
        ace.finalize(loanId);
    }

    /// @notice A reverting price past the grace: the lens answers true and `finalize` takes the need.
    function test_Lens_Settleable_UnreadablePastTheGrace_IsTrue() public {
        AceLens lens = new AceLens(address(ace));
        uint256 loanId = _openAt(id, 6500);
        _warpBy(STEP);
        _printBps(6400);
        rec.setSick(true);
        _warpTo(read.loan(loanId).expiry + GRACE - 1);
        vm.expectRevert(RecordUnreadable.selector);
        lens.settleable(loanId);
        _warpTo(read.loan(loanId).expiry + GRACE);
        assertTrue(lens.settleable(loanId), "past the grace an unreadable price no longer holds the door");
        vm.prank(keeper);
        ace.finalize(loanId);
        assertEq(read.invPotOf(id, loanId), _need(D), "and finalize takes the need");
    }

    /// @notice Band off, the lens reads the door's price as band on does: an answered zero inside the term is not settleable, and finalize refuses.
    function test_Lens_Settleable_BandOff_DarkInTheTerm_IsFalseAndFinalizeRefuses() public {
        AceLens lens = new AceLens(address(ace));
        uint256 loanId = _openAt(bandOff, 6500);
        _warpBy(STEP);
        _printBps(6400);
        rec.setMinPrice(0);
        assertFalse(lens.settleable(loanId), "band off, a dark price holds the door");
        vm.prank(keeper);
        vm.expectRevert(NoRecordPrice.selector);
        ace.finalize(loanId);
    }

    /// @notice Band off, a reverting price inside the term: the lens reverts `RecordUnreadable` where `finalize` does, never answers false.
    function test_Lens_Settleable_BandOff_UnreadableInTheTerm_RevertsAsFinalizeDoes() public {
        AceLens lens = new AceLens(address(ace));
        uint256 loanId = _openAt(bandOff, 6500);
        _warpBy(STEP);
        _printBps(6400);
        rec.setSick(true);
        vm.expectRevert(RecordUnreadable.selector);
        lens.settleable(loanId);
        vm.prank(keeper);
        vm.expectRevert(RecordUnreadable.selector);
        ace.finalize(loanId);
    }

    /* ================================ live facts the trigger-take suite carried ================================ */

    /// @notice A stranger's settlement leaves the debt word as it stood while `debtOf` reads zero; `HubLoanTerm.debtSlot` names that word.
    function test_StoredDebtWord_AStrangerSettlesAndTheWordKeepsTheDebtItSettled() public {
        uint256 loanId = _openAt(bandOff, 6500);
        _repayFrom(borrower, loanId, 21_000e6);
        uint256 debt = D - 21_000e6;
        assertEq(ace.debtOf(loanId), debt, "PREMISE: the live debt is what the repay left");
        _warpBy(STEP);
        _printBps(4000);
        vm.prank(address(0x57A2A6E2));
        ace.finalize(loanId);
        assertEq(ace.debtOf(loanId), 0, "PREMISE: a settled loan owes nothing through debtOf");
        bytes32 slot = HubLoanTerm.debtSlot(loanId);
        assertEq(uint256(ace.extsload(slot)), debt, "the debt slot still holds the debt the settlement retired");
        assertEq(new AceLens(address(ace)).loan(loanId).debt, debt, "and the lens decodes the same word");
        assertEq(uint256(ace.extsload(bytes32(uint256(slot) - 1))), 0, "the word under it is the units word, which settlement zeroed");
        assertEq(bytes32(uint256(slot) + 1), HubLoanTerm.slot(loanId), "and the word over it is the term word");
    }

    /// @dev A band-off loan at 65% seized in the term at a 64% print: the take is the debt at the record, a spread over the need.
    function _spreadPot() internal returns (uint256 loanId, uint256 pot) {
        loanId = _openAt(bandOff, 6500);
        _warpBy(STEP);
        _printBps(6400);
        vm.prank(keeper);
        ace.finalize(loanId);
        pot = read.invPotOf(bandOff, loanId);
        assertGt(pot, _need(D), "PREMISE: the recorded spread landed over the need");
    }

    /// @notice LR-9 after a RECORDED spread at the record: backed burns net of outflow equal the inventory, before and after the in-kind exit.
    function test_LR9_HoldsAcrossARecordedSpreadAndItsInKindExit() public {
        AceLens lens = new AceLens(address(ace));
        uint256 burnsBefore = read.marketState(bandOff).cumulativeBackedBurns;
        (uint256 loanId, uint256 pot) = _spreadPot();
        MarketState memory st = read.marketState(bandOff);
        assertEq(st.cumulativeBackedBurns - burnsBefore, pot, "backed burns moved by the whole pot, spread included");
        assertEq(st.cumulativeBackedBurns - st.netSyntheticOutflow, pot, "LR-9: backed burns net of outflow != the inventory");
        assertEq(lens.headroom(bandOff), pot, "LR-9: AceLens.headroom() != the inventory");
        assertEq(read.poolLent(bandOff), 0, "the spread inflated retired principal: lent must fall by the claim alone");
        vm.prank(alice);
        uint256 out = ace.redeemInKind(loanId, alice);
        assertEq(out, pot, "the lender redeems the whole pot in kind");
        assertEq(coll.balanceOf(alice), pot, "and holds every unit of it");
        st = read.marketState(bandOff);
        assertEq(st.cumulativeBackedBurns - st.netSyntheticOutflow, read.invPotOf(bandOff, loanId), "LR-9 broke once the spread left in kind");
        assertEq(lens.headroom(bandOff), 0, "headroom drifted from the emptied inventory");
    }

    /// @notice LR-9 across a recorded spread, a stranger's partial buy at the ask, and the lender's in-kind exit of the rest.
    function test_LR9_HoldsAcrossARecordedSpreadThenABuyThenTheInKindExit() public {
        AceLens lens = new AceLens(address(ace));
        (uint256 loanId, uint256 pot) = _spreadPot();
        _printBps(10000);
        _warpAtLeastTo(read.inventoryAskOpensAt(loanId));
        address buyer = address(0xB1B1);
        uint256 spend = 100e6;
        usdc.mint(buyer, spend);
        vm.startPrank(buyer);
        usdc.approve(address(ace), spend);
        (uint256 bought, uint256 paid) = ace.buyInventory(loanId, spend, 0, buyer);
        vm.stopPrank();
        assertGt(bought, 0, "PREMISE: the buy filled");
        assertLt(bought, pot - _need(D), "PREMISE: a partial fill, smaller even than the spread");
        assertGe(paid * S, bought * par, "at no less than the market's price");
        assertEq(coll.balanceOf(buyer), bought, "the buyer holds what it bought");
        assertEq(read.invPotOf(bandOff, loanId), pot - bought, "and the pot fell by exactly that");
        MarketState memory st = read.marketState(bandOff);
        assertEq(st.cumulativeBackedBurns - st.netSyntheticOutflow, pot - bought, "LR-9 after the buy");
        assertEq(lens.headroom(bandOff), pot - bought, "headroom after the buy");
        vm.prank(alice);
        uint256 out = ace.redeemInKind(loanId, alice);
        assertEq(out, pot - bought, "the lender redeems the rest in kind");
        assertEq(read.invPotOf(bandOff, loanId), 0, "which empties the pot");
        st = read.marketState(bandOff);
        assertEq(st.cumulativeBackedBurns - st.netSyntheticOutflow, 0, "LR-9 once the spread left by trade and in kind");
        assertEq(lens.headroom(bandOff), 0, "headroom once the pot is empty");
    }

    /// @notice CONTROL: a RECORDLESS loan on its line at tenor, where the clamp binds: the take is the lot less the sliver, the borrower keeps nothing.
    function test_Control_RecordlessOnTheLine_TheClampTakesTheLotLessTheSliver() public {
        _deposit(recordless, alice, 2 * D);
        _budget();
        uint256 lot = FullMath.mulDivRoundingUp(K * D, S, par * 1e18) + 1;
        coll.mint(borrower, lot);
        vm.prank(borrower);
        uint256 loanId = ace.open(recordless, lot, D, 0, borrower, OpenBounds(0, 0, 0));
        uint256 sliver = _sliver(D);
        assertGt(sliver, 0, "PREMISE: a real sliver comes off");
        _warpAtLeastTo(read.loan(loanId).expiry);
        vm.prank(keeper);
        ace.forceClose(loanId);
        assertEq(read.invPotOf(recordless, loanId), lot - sliver, "the clamp takes the lot less the sliver");
        assertEq(read.unitsOwedOf(loanId, borrower), 0, "and leaves the borrower nothing");
        assertEq(read.unitsOwedOf(loanId, keeper), sliver, "the keeper took exactly the debt-sized sliver");
        (uint256 shortUnits, uint256 shortQuote) = read.shortfallOf(loanId);
        assertEq(shortUnits + shortQuote, 0, "a covered settlement records no shortfall");
    }

    /* ================================ band off, exactly ================================ */

    /// forge-config: default.fuzz.runs = 64
    /// @notice Band off, in the term, ps under P: the take is EXACTLY the least lot worth the debt at the record, strictly under the line there.
    function testFuzz_BandOff_InTerm_TheTakeIsTheExactCeilAtTheRecord(uint256 thetaBps, uint256 printBps) public {
        thetaBps = bound(thetaBps, 3000, 9000);
        printBps = bound(printBps, 500, thetaBps - 1);
        uint256 loanId = _openAt(bandOff, thetaBps);
        _warpBy(STEP);
        _printBps(printBps);
        uint256 lot = read.loan(loanId).collateralUnits;
        vm.prank(keeper);
        ace.finalize(loanId);
        uint256 pot = read.invPotOf(bandOff, loanId);
        uint256 ps = _pxOf(printBps);
        uint256 room = lot - _sliver(D);
        if (FullMath.mulDivRoundingUp(D, S, ps) <= room) _assertIsTheCeilAt(pot, D, ps, "band off, in term");
        else assertEq(pot, room, "past the lot the take is the lot less the sliver");
        assertLt(pot, FullMath.mulDivRoundingUp(K * D, S, ps * 1e18) + 1, "strictly under the coverage line at the record");
        assertEq(read.unitsOwedOf(loanId, borrower), lot - _sliver(D) - pot, "the borrower is credited the lot less the sliver and the take");
    }

    /// forge-config: default.fuzz.runs = 64
    /// @notice Band off, at expiry, any record from 5% to 150% of par: the ceil at the record under P, the need over it, the lot past the sliver at most.
    function testFuzz_BandOff_AtExpiry_TheTakeIsTheCeilUnderPAndTheNeedOverIt(uint256 printBps) public {
        printBps = bound(printBps, 500, 15000);
        uint256 loanId = _openAt(bandOff, 6500);
        _warpBy(STEP);
        _printBps(printBps);
        uint256 lot = read.loan(loanId).collateralUnits;
        _warpAtLeastTo(read.loan(loanId).expiry);
        vm.prank(keeper);
        ace.forceClose(loanId);
        uint256 pot = read.invPotOf(bandOff, loanId);
        uint256 ps = _pxOf(printBps);
        uint256 room = lot - _sliver(D);
        if (ps >= par) assertEq(pot, _need(D), "at or over the price the need binds");
        else if (FullMath.mulDivRoundingUp(D, S, ps) <= room) _assertIsTheCeilAt(pot, D, ps, "band off, at expiry");
        else assertEq(pot, room, "past the lot the take is the lot less the sliver");
    }
}

/// @notice A vault batch's end step, alone: `AceVaultFlows.endLoan` over each id.
contract HardeningEndLoanBatch {
    function endAll(address ace, uint256[] calldata ids) external {
        for (uint256 i; i < ids.length; ++i) {
            AceVaultFlows.endLoan(ace, ids[i]);
        }
    }
}
