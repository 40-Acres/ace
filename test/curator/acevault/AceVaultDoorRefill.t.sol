// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {AceVaultFlows, Terms} from "../../../src/vault/libraries/AceVaultFlows.sol";
import {AceVaultDoorRig} from "../vault/AceVaultDoorRig.sol";

/// @dev The lens view these rows read beside the vault's own gate.
interface IRefillLens {
    function entryGate(address vault) external view returns (bytes4 reason, uint256 until);
}

/// @title AceVaultDoorRefill
/// @notice Door mode books a door's return into NAV at once while a counted fall stands; only the burnt gain it re-covers vests again.
/// @notice Entry reopens at the key's close at a price already holding the recovery, and a door vault never stores a trough hold.
contract AceVaultDoorRefillTest is AceVaultDoorRig {
    uint256 internal constant P = 40_000e6; // a loan of 4% of NAV, inside the row
    uint256 internal constant BIG = 80_000e18; // twice the principal's units at the record's 2 USDC
    uint256 internal constant ENTRY = 1_000_000e6;
    uint256 internal constant GAIN = 10_000e6; // a donation of 1% of NAV, under the gain gate
    uint256 internal constant REFILL = 11; // the refill's word, at its offset from `ace.curatorvault`

    // ---- reads ----

    function _word(uint256 k) internal view returns (uint256) {
        bytes32[] memory s = new bytes32[](1);
        s[0] = bytes32(uint256(AceVaultFlows.ROOT) + k);
        return uint256(vault.extsload(s)[0]);
    }

    function _hold() internal view returns (uint48) {
        return uint48(_word(2) >> 200);
    }

    function _maturity() internal view returns (uint64) {
        return uint64(_word(2) >> 128);
    }

    /// @dev The refill's word: the deficit, the burnt gain, and whether a counted fall stands.
    function _refill() internal view returns (uint256 deficit, uint256 burnt, bool stands) {
        uint256 w = _word(REFILL);
        (deficit, burnt, stands) = (uint120(w), uint120(w >> 120), (w >> 240) & 1 != 0);
    }

    function _assertCleared(string memory why) internal view {
        (uint256 deficit, uint256 burnt, bool stands) = _refill();
        assertEq(deficit, 0, why);
        assertEq(burnt, 0, why);
        assertFalse(stands, why);
    }

    /// @dev The deferred gain the next sync would leave.
    function _deferred() internal view returns (uint256) {
        return vault.grossNav() - vault.totalAssets();
    }

    function _worth(address who) internal view returns (uint256) {
        return vault.previewRedeem(vault.balanceOf(who));
    }

    /// @dev Entry is open by the view, the lens and the verb alike.
    function _assertOpen() internal {
        (bytes4 reason,) = IRefillLens(address(lens)).entryGate(address(vault));
        assertEq(reason, bytes4(0), "the lens named a reason entry is shut");
        assertGt(vault.maxDeposit(bob), 0, "maxDeposit read shut");
        assertGt(vault.maxMint(bob), 0, "maxMint read shut");
    }

    // ---- the loan and its seizure ----

    /// @dev A loan of `P` against `BIG` units, its fee seen by a crank so it has vested by the expiry, then the clock past it.
    function _lapse() internal returns (uint256 loanId) {
        terms.setTerms(_doorMarket(address(coll), record), Terms({units: BIG, principal: P, tenor: 0, minBufferWad: 0}));
        loanId = _borrowAs(borrower, address(coll), BIG, P);
        vault.crank();
        _warpTo(read.loan(loanId).expiry + 1);
    }

    /// @dev The door collects `loanId`: NAV and the deferred gain just before, the trough after, and the key's booked value.
    function _seizeNow(uint256 loanId) internal returns (uint256 booked, uint256 navPre, uint256 deferredPre, uint256 trough) {
        (navPre, deferredPre) = (vault.totalAssets(), _deferred());
        _collect(loanId);
        bool open;
        (booked, open,) = _seized(address(coll));
        assertTrue(open, "premise: the collect opened the key");
        trough = vault.totalAssets();
        assertEq(_hold(), 0, "a door vault stored a trough hold");
        (uint256 deficit, uint256 burnt, bool stands) = _refill();
        assertTrue(stands, "the collect's sweep did not count the fall over the open key");
        assertEq(deficit, Math.saturatingSub(navPre, trough), "the deficit is not the NAV the fall took");
        assertEq(burnt, deferredPre - vault.unvested(), "the burnt gain is not the deferred gain the fall retired");
        assertEq(vault.maxDeposit(bob), 0, "premise: the open key shuts entry");
    }

    /// @dev Bob enters `ENTRY` now; a window later, bob's worth and alice's, beside alice's worth with no entrant.
    function _entrantAfterWindow() internal returns (uint256 bobOut, uint256 aliceWith, uint256 aliceWithout) {
        uint256 snap = vm.snapshotState();
        _lp(bob, ENTRY);
        _warpBy(VEST_W);
        vault.crank();
        (bobOut, aliceWith) = (_worth(bob), _worth(alice));
        vm.revertToState(snap);
        _warpBy(VEST_W);
        vault.crank();
        aliceWithout = _worth(alice);
    }

    function _assertEntrantTakesNone() internal {
        (uint256 bobOut, uint256 aliceWith, uint256 aliceWithout) = _entrantAfterWindow();
        emit log_named_uint("entrant's worth a window after entering", bobOut);
        assertLe(bobOut, ENTRY, "the entrant took a share of a recovery it never funded");
        assertApproxEqAbs(bobOut, ENTRY, 2, "the entrant is not worth its entry to two atoms");
        assertGe(aliceWith + 1, aliceWithout, "the stayer, who bore the loss, lost more than an atom to the entrant");
    }

    // ---- the refill ----

    /// @notice The door returns the booked value with `closes`: the fall is back in NAV in that call, entry reopens, and an entrant takes none of it.
    /// @notice RS-2c PoC, door form, restated as a measure: the successor to the retired Suite_DoorReturnEntry row.
    function test_Refill_AClosingReturnBooksTheRecoveryAtOnce() public {
        (uint256 booked, uint256 navPre, uint256 deferredPre, uint256 trough) = _seizeNow(_lapse());
        assertEq(deferredPre, 0, "premise: nothing vests at the default");
        _give(address(coll), booked, true);
        assertEq(vault.unvested(), 0, "the return vests");
        assertEq(vault.totalAssets(), trough + booked, "the return did not book into NAV at once");
        assertGe(vault.totalAssets(), navPre, "NAV is not back to its level before the default");
        assertEq(_hold(), 0, "a door vault stored a trough hold");
        _assertCleared("the closing return's sweep left the count standing");
        _assertOpen();
        _assertEntrantTakesNone();
    }

    /// @notice A gain vesting at the default is burnt by the fall; the return re-covers it as a fresh vest, never faster than it was.
    function test_Refill_TheBurntGainVestsAgainNeverFaster() public {
        uint256 loanId = _lapse();
        usdc.mint(address(vault), GAIN);
        vault.crank();
        _warpBy(VEST_W / 2);
        uint64 wasMaturity = _maturity();
        (uint256 booked,, uint256 deferredPre, uint256 trough) = _seizeNow(loanId);
        (uint256 deficit, uint256 burnt,) = _refill();
        assertGt(burnt, 0, "premise: the fall burnt the pending gain");
        assertGe(booked - deficit, burnt, "premise: the return covers the deficit and the burnt gain");
        _give(address(coll), booked, true);
        assertEq(vault.totalAssets(), trough + booked - burnt, "the return did not book at once past the burnt slice");
        assertGe(vault.unvested() + 1, deferredPre, "the burnt gain came back smaller than it was");
        assertGe(_maturity(), wasMaturity, "the re-covered gain matures sooner than it would have");
        _assertCleared("the closing return's sweep left the count standing");
        _assertOpen();
    }

    /// @notice A sale over the claim, as a lender fee or an over-take: the income above the fall books at once, so a later entrant takes none of it.
    function test_Refill_IncomeAboveTheFallBooksAtOnce() public {
        (uint256 booked,,, uint256 trough) = _seizeNow(_lapse());
        uint256 cash = booked + booked / 2;
        _give(address(coll), cash, true);
        assertEq(vault.unvested(), 0, "the income above the fall vests");
        assertEq(vault.totalAssets(), trough + cash, "the return did not book into NAV at once");
        _assertOpen();
        _assertEntrantTakesNone();
    }

    /// @notice A return that leaves the key open books at once and keeps the count; entry waits for the close.
    function test_Refill_AReturnThatLeavesTheKeyOpenBooksAtOnce() public {
        (uint256 booked,,, uint256 trough) = _seizeNow(_lapse());
        (uint256 deficit,,) = _refill();
        uint256 half = booked / 2;
        assertLt(half, deficit, "premise: half the booked value is under the deficit");
        _give(address(coll), half, false);
        assertEq(vault.totalAssets(), trough + half, "the open-key return did not book at once");
        assertEq(vault.unvested(), 0, "the open-key return vests");
        (uint256 left,, bool stands) = _refill();
        assertTrue(stands, "a return with the key open cleared the count");
        assertEq(left, deficit - half, "the deficit did not fall by the cash");
        assertEq(vault.maxDeposit(bob), 0, "entry opened over an open key");
        _give(address(coll), booked - half, true);
        assertEq(vault.totalAssets(), trough + booked, "the closing return did not book at once");
        _assertCleared("the closing return's sweep left the count standing");
        _assertOpen();
    }

    // ---- the count clears at any sync with nothing unsold ----

    /// @notice A close with no cash clears the count, so cash the door returns later vests as any gain does.
    function test_Refill_ACashlessCloseClearsTheCountSoALaterReturnVests() public {
        (uint256 booked,,, uint256 trough) = _seizeNow(_lapse());
        _give(address(coll), 0, true);
        _assertCleared("the cashless close left the count standing");
        _assertOpen();
        _give(address(coll), booked, false);
        assertEq(vault.totalAssets(), trough, "a return after the count cleared booked at once");
        assertApproxEqAbs(vault.unvested(), booked, 1, "a return after the count cleared did not vest");
    }

    /// @notice An accepted write-off lands with no sync; the next sync, a return's own, finds nothing unsold and clears the count first.
    function test_Refill_AWriteOffLandsWithNoSyncAndTheNextSyncClears() public {
        (uint256 booked,,,) = _seizeNow(_lapse());
        vm.prank(curator);
        dv.submitWriteOff(address(coll));
        _warpBy(CAP_LOCK);
        dv.acceptWriteOff(address(coll));
        (,, bool stands) = _refill();
        assertTrue(stands, "premise: the write-off lands with no sync");
        _assertOpen();
        uint256 nav = vault.totalAssets();
        _give(address(coll), booked, false);
        _assertCleared("the return's sync over nothing unsold left the count standing");
        assertEq(vault.totalAssets(), nav, "a return after the write-off booked at once");
        assertApproxEqAbs(vault.unvested(), booked, 1, "a return after the write-off did not vest");
    }

    /// @notice The guardian's exemption stores no hold, its next sync clears the count, and a later sale of the exempted goods vests to all holders.
    /// @notice A measured row: an entrant after the exemption shares that sale, bounded by its share of the vault.
    function test_Refill_AnExemptionClearsTheCountAndALaterSaleVests() public {
        (uint256 booked,,, uint256 trough) = _seizeNow(_lapse());
        (, uint256 settled) = ace.lenderUnresolved(address(vault), address(usdc));
        vm.prank(guardian);
        vault.exemptDeadPots(settled);
        assertEq(_hold(), 0, "the exemption stored a trough hold on a door vault");
        vault.crank();
        _assertCleared("a sync over the exemption left the count standing");
        _assertOpen();
        _lp(bob, ENTRY);
        _give(address(coll), booked, true);
        assertApproxEqAbs(vault.unvested(), booked, 1, "the exempted goods' late sale did not vest");
        _warpBy(VEST_W);
        vault.crank();
        uint256 bobGain = Math.saturatingSub(_worth(bob), ENTRY);
        emit log_named_uint("entrant's share of an exempted key's late sale", bobGain);
        assertLe(bobGain, Math.mulDiv(booked, ENTRY, ENTRY + trough) + 1, "the entrant took more than its share of the late sale");
    }

    // ---- what the count sees ----

    /// @notice A stranger's `forceClose` is counted at the next sync over the hub's unsold pot, and the door's later return refills it.
    function test_Refill_AThirdPartySettleIsCountedAtTheNextSync() public {
        uint256 loanId = _lapse();
        uint256 navPre = vault.totalAssets();
        vm.prank(stranger);
        ace.forceClose(loanId);
        vault.crank();
        uint256 trough = vault.totalAssets();
        (uint256 deficit,, bool stands) = _refill();
        assertTrue(stands, "the crank did not count the fall over the hub's unsold pot");
        assertEq(deficit, navPre - trough, "the deficit is not the NAV the fall took");
        _collect(loanId);
        assertEq(vault.totalAssets(), trough, "premise: the collect moved NAV");
        (uint256 booked,,) = _seized(address(coll));
        _give(address(coll), booked, true);
        assertEq(vault.totalAssets(), trough + booked, "the return did not book into NAV at once");
        _assertOpen();
    }

    /// @notice A second loan settled by a stranger while a key is open: the return's own opening sync counts that fall, and its body refills it.
    function test_Refill_AFallFirstSeenByAReturnIsRefilledInItsCall() public {
        terms.setTerms(_doorMarket(address(coll), record), Terms({units: BIG, principal: P, tenor: 0, minBufferWad: 0}));
        uint256 a = _borrowAs(borrower, address(coll), BIG, P);
        terms.setTerms(_doorMarket(address(coll), record), Terms({units: 10_000e18, principal: 5_000e6, tenor: 0, minBufferWad: 0}));
        uint256 b = _borrowAs(stranger, address(coll), 10_000e18, 5_000e6);
        vault.crank();
        _warpTo(read.loan(a).expiry + 1);
        (uint256 booked,,,) = _seizeNow(a);
        (uint256 deficitA,,) = _refill();
        uint256 before = vault.totalAssets();
        vm.prank(stranger);
        ace.forceClose(b);
        uint256 nav = vault.totalAssets();
        uint256 fallB = before - nav;
        assertGt(fallB, 0, "premise: the second settle took NAV");
        _give(address(coll), booked, false);
        assertEq(vault.totalAssets(), nav + booked, "the return did not refill the fall its own sync first saw");
        assertEq(vault.unvested(), 0, "the return vests");
        (uint256 left,, bool stands) = _refill();
        assertTrue(stands, "the count cleared over two unsold lots");
        assertEq(left, deficitA + fallB - booked, "the deficit is not both falls less the cash");
    }

    /// @notice Unseen income nets a stranger's settle, so no sync sees a fall; the door's collect still stands the loss, and its return books at once.
    function test_Refill_ACollectStandsANettedLossSoItsReturnBooksAtOnce() public {
        uint256 loanId = _lapse();
        usdc.mint(address(vault), 2 * P); // income no sync has seen, past the fall it nets
        vm.prank(stranger);
        ace.forceClose(loanId);
        _collect(loanId);
        (uint256 deficit, uint256 burnt, bool stands) = _refill();
        assertTrue(stands, "the collect did not stand the netted loss");
        assertEq(deficit, 0, "premise: no sync saw a fall");
        assertEq(burnt, 0, "premise: no fall burnt a gain");
        assertEq(_hold(), 0, "a door vault stored a trough hold");
        (uint256 nav, uint256 deferred) = (vault.totalAssets(), vault.unvested());
        (uint256 booked,,) = _seized(address(coll));
        _give(address(coll), booked, true);
        assertEq(vault.totalAssets(), nav + booked, "the return over a netted loss did not book at once");
        assertEq(vault.unvested(), deferred, "the return over a netted loss vests");
        _assertCleared("the closing return's sweep left the count standing");
    }

    /// @notice The count saturates at its width: a fall onto a full deficit and a return after it never revert.
    function test_Refill_TheCountSaturatesAndNeverReverts() public {
        uint256 loanId = _lapse();
        vm.prank(stranger);
        ace.forceClose(loanId);
        uint256 max = type(uint120).max;
        vm.store(address(vault), bytes32(uint256(AceVaultFlows.ROOT) + REFILL), bytes32((max - 1) | ((max - 1) << 120) | (uint256(1) << 240)));
        vault.crank();
        _collect(loanId);
        (uint256 deficit,, bool stands) = _refill();
        assertEq(deficit, max, "the deficit did not saturate at its width");
        assertTrue(stands, "the count cleared");
        (uint256 booked,,) = _seized(address(coll));
        _give(address(coll), booked, true);
        _assertCleared("the closing return's sweep left the count standing");
    }
}
