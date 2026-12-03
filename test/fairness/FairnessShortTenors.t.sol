// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {PolicyRefused} from "../../src/ace/hub/Borrower.sol";
import {LoanClosed} from "../../src/ace/hub/Ace.sol";
import {MarketParams} from "../../src/ace/hub/Types.sol";
import {BorrowRequest} from "../../src/vault/libraries/AceVaultFlows.sol";
import {TenorSetRig} from "../curator/vault/TenorSetRig.sol";
import {IAceVaultLens, VaultLens} from "../utils/VaultLens.sol";

/// @title FairnessShortTenors
/// @notice A-5's fairness rows: what a minute-to-an-hour loan on the stocks terms leaves each party, where the review priced a boundary or found a residual.
/// @notice S-22, ruled DISCLOSE: an LP's free, revocable exit request forces a sub-hour loan to expiry, moving `D (v/P - 1)` to the vault.
/// @notice S-23, ruled ACCEPT AND DISCLOSE: a self-settled sub-hour expiry in a lit-stale silence leaves the lender short at the true price.
/// @notice F2.7 at 60 s: one second late, the absent borrower forfeits `D (v/P - 1)`, and the expiry second is a race.
contract FairnessShortTenorsTest is TenorSetRig {
    uint256 internal constant Q96 = 1 << 96;

    /// @dev The units the market's need takes for `debt`, and the record's price now, both Q96 in the market's terms.
    function _needAndRecord(uint256 id, uint256 debt) internal view returns (uint256 need, uint256 v) {
        MarketParams memory mp = ace.idToMarketParams(read.loan(id).market);
        need = FullMath.mulDivRoundingUp(debt, Q96, mp.price);
        v = rec.minPrice(address(usdc), address(stock));
    }

    /// @dev The units a settlement took off the borrower: the pledge less what it was credited back.
    function _taken(uint256 id, uint256 units) internal view returns (uint256) {
        return units - read.unitsOwedOf(id, borrower);
    }

    /* ============================== S-22: THE REVOCABLE VETO ============================== */

    /// @notice KNOWN RESIDUAL (S-22, ruled disclose): an LP's request outweighing idle refuses a 59-minute loan's extension; at expiry the take is
    /// @notice the need, the borrower forfeits `D (v/P - 1)` to the vault, and the request is cancelled after, its every share handed back.
    /// @notice A sub-hour loan is repay-at-expiry. The vault's NAV then waits on the door's sale of the taken units, as after any default.
    function test_Residual_A5_ARevocableRequestForcesASubHourLoanToExpiry() public {
        uint256 id = _borrow(vault, 59 minutes);
        uint256 shares = vault.balanceOf(alice);
        uint256 worth = vault.convertToAssets(shares);
        assertGt(worth, vault.idle(), "premise: the request outweighs idle");
        vm.prank(alice);
        vault.requestExit(shares);
        _warpBy(30 minutes);
        vm.prank(borrower);
        vm.expectRevert(PolicyRefused.selector);
        ace.extend(id, 0, "");
        uint256 debt = ace.debtOf(id);
        _warpTo(read.loan(id).expiry);
        (uint256 need, uint256 v) = _needAndRecord(id, debt);
        vm.prank(stranger);
        ace.forceClose(id);
        uint256 taken = _taken(id, UNITS);
        assertEq(taken, need, "the take at expiry is not the need");
        MarketParams memory mp = ace.idToMarketParams(read.loan(id).market);
        uint256 loss = FullMath.mulDiv(taken, v, Q96) - debt;
        assertApproxEqAbs(loss, FullMath.mulDiv(debt, v, mp.price) - debt, 2, "the borrower's forfeit is not D (v/P - 1)");
        assertGt(loss * 10_000 / debt, 6000, "premise: at buffer 4000 the forfeit is two-thirds of D");
        _assertTheVaultCollects(id, need, debt, v, loss);
        vm.prank(alice);
        vault.cancelExit(shares);
        assertEq(vault.balanceOf(alice), shares, "the cancel did not hand back every share: the veto cost the requester");
    }

    /// @dev The vault's side of S-22: a collect hands the door the pot, `need` units, booked at its senior claim, the debt and no more.
    /// @dev The forfeit rides in the units: valued at the record they are worth the claim plus `D (v/P - 1)`, which only the door's sale realizes.
    function _assertTheVaultCollects(uint256 id, uint256 need, uint256 debt, uint256 v, uint256 loss) internal {
        IAceVaultLens vlens = VaultLens.deploy();
        MarketParams memory mp = ace.idToMarketParams(read.loan(id).market);
        uint256 held = stock.balanceOf(address(bt));
        (uint256 seizedBefore,,) = vlens.seizedOf(address(vault), address(stock));
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        vm.prank(stranger);
        bt.collectForfeited(ids);
        assertEq(stock.balanceOf(address(bt)) - held, need, "the door did not receive the pot");
        (uint256 seized,,) = vlens.seizedOf(address(vault), address(stock));
        uint256 booked = FullMath.mulDiv(need, mp.price, Q96);
        assertEq(seized - seizedBefore, booked, "the vault did not book the pot at its senior claim");
        assertGe(booked, debt, "the senior claim is under the debt it retired");
        assertApproxEqAbs(FullMath.mulDiv(need, v, Q96) - booked, loss, 2, "the pot at the record is not the claim and the forfeit");
    }

    /// @notice S-22's ruled remedy at a 60 s tenor: a dust request shuts a fully lent vault's gate; a paydown of the shortfall and a crank reopen it.
    function test_A5_ADustRequest_PaydownAndCrankLandTheShortExtension() public {
        uint256 principal = vault.idle() - 11e6;
        vm.prank(borrower);
        uint256 id = vault.borrow(BorrowRequest(address(stock), 150e18, principal, 60, 0, 0, 0), "", "");
        uint256 dust = vault.convertToShares(20e6);
        vm.prank(alice);
        vault.requestExit(dust);
        assertGt(vault.convertToAssets(dust), vault.idle(), "premise: a dust request outweighs idle");
        _warpBy(10);
        vm.prank(borrower);
        vm.expectRevert(PolicyRefused.selector);
        ace.extend(id, 0, "");
        vm.prank(borrower);
        ace.repay(id, 20e6);
        vault.crank();
        vm.prank(borrower);
        ace.extend(id, 0, "");
        assertEq(read.loan(id).expiry, _now() + 60, "the paydown and crank did not land the extension");
    }

    /* ============================== S-23: A LIT-STALE EXPIRY ============================== */

    /// @notice KNOWN RESIDUAL (S-23, ruled accept and disclose): a 59-minute loan opened on a held round, its true price 55% of it, self-settled at
    /// @notice expiry before the feed prints, takes the need at P: the lender is short at the truth. Settled at a relit record, the twin is whole.
    function test_Residual_A5_ASubHourExpiryUnderAHeldRoundTakesTheNeedAtP() public {
        uint256 id = _borrow(vault, 59 minutes);
        uint256 debt = ace.debtOf(id);
        _warpTo(read.loan(id).expiry);
        (uint256 need, uint256 held) = _needAndRecord(id, debt);
        uint256 truth = held * 55 / 100;
        uint256 snap = vm.snapshotState();
        vm.prank(borrower);
        ace.forceClose(id);
        uint256 stale = _taken(id, UNITS);
        assertEq(stale, need, "the self-settlement on the held round did not take the need");
        uint256 atTruth = FullMath.mulDiv(stale, truth, Q96);
        assertLt(atTruth, debt, "the lender is not short at the true price");
        assertLe((debt - atTruth) * 10_000 / debt, 2000, "the lender's shortfall passes 20% of D");
        vm.revertToState(snap);
        feed.pushAnswer(PX * 55 / 100); // the feed prints the truth before anyone settles
        assertApproxEqRel(rec.minPrice(address(usdc), address(stock)), truth, 1e15, "premise: the relit record reads the truth");
        vm.prank(stranger);
        ace.forceClose(id);
        uint256 lit = _taken(id, UNITS);
        assertGt(lit, stale, "the twin at the truth took no more");
        assertGe(FullMath.mulDiv(lit, rec.minPrice(address(usdc), address(stock)), Q96), debt, "the twin at the truth left the lender short");
    }

    /* ============================== S-26: F2.7 AT A MINUTE ============================== */

    /// @notice F2.7 at 60 s: a full repay a second before expiry returns every unit; at the expiry second a settlement ordered first takes the need,
    /// @notice the borrower's forfeit exactly `D (v/P - 1)` and a ceil's sliver, and its repay after refuses.
    function test_A5_F2_7_AOneSecondLateRepay_LosesTheForfeit() public {
        uint256 id = _borrow(vault, 60);
        uint256 debt = ace.debtOf(id);
        uint64 x = read.loan(id).expiry;
        uint256 snap = vm.snapshotState();
        _warpTo(x - 1);
        vm.prank(borrower);
        ace.repay(id, debt);
        assertEq(read.unitsOwedOf(id, borrower), UNITS, "a repay a second early did not return every unit");
        vm.revertToState(snap);
        _warpTo(x);
        (uint256 need, uint256 v) = _needAndRecord(id, debt);
        vm.prank(stranger);
        ace.forceClose(id);
        assertEq(_taken(id, UNITS), need, "the settlement at the expiry second did not take the need");
        MarketParams memory mp = ace.idToMarketParams(read.loan(id).market);
        assertApproxEqAbs(FullMath.mulDiv(need, v, Q96) - debt, FullMath.mulDiv(debt, v, mp.price) - debt, 2, "the forfeit is not D (v/P - 1) and a sliver");
        vm.prank(borrower);
        vm.expectRevert(LoanClosed.selector);
        ace.repay(id, debt);
    }
}
