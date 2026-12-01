// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {MockStakeVault} from "../../mocks/MockStakeVault.sol";
import {MockPersistenceRecord} from "../../mocks/MockPersistenceRecord.sol";
import {PolicyRefused} from "../../../src/ace/hub/Borrower.sol";
import {AceVaultFlows, Terms} from "../../../src/vault/libraries/AceVaultFlows.sol";
import {IAceVaultDoor} from "../../../src/interfaces/IAceVaultDoor.sol";
import {AceVaultDoorRig} from "../vault/AceVaultDoorRig.sol";

/// @title AceVaultHoldDoorBooked
/// @notice Door mode's count over a booked default: a fall netted by unseen income adds no deficit, but the collect stands the loss, so its sale books at once.
/// @notice The count has no materiality floor: a fully recovered smallest default books at once and opens entry at its return.
/// @notice A door vault stores no trough hold, so neither the hub's roll nor the vault's `extendFor` relaxes the exit gate over an uncovered request.
contract AceVaultHoldDoorBookedTest is AceVaultDoorRig {
    uint256 internal constant ENTRY = 1_000_000e6;
    uint256 internal constant SEIZED_SLOT_OFFSET = 9;
    uint256 internal constant REFILL = 11; // the refill's word, at its offset from `ace.curatorvault`

    MockStakeVault internal coll2; // a collateral on the uncapped wildcard, for the loans too large for the rig's row
    MockPersistenceRecord internal record2;

    function setUp() public virtual override {
        super.setUp();
        coll2 = new MockStakeVault(43);
        record2 = _record(address(coll2));
    }

    // ---- reads ----

    function _word(uint256 k) internal view returns (uint256) {
        bytes32[] memory s = new bytes32[](1);
        s[0] = bytes32(uint256(AceVaultFlows.ROOT) + k);
        return uint256(vault.extsload(s)[0]);
    }

    function _hold() internal view returns (uint48) {
        return uint48(_word(2) >> 200);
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

    // ---- loans ----

    /// @dev A door-mode loan of `p` on `units` of `c`, priced off `r`, to `who`.
    function _loanOn(address who, MockStakeVault c, MockPersistenceRecord r, uint256 units, uint256 p) internal returns (uint256 id) {
        terms.setTerms(_doorMarket(address(c), r), Terms({units: units, principal: p, tenor: 0, minBufferWad: 0}));
        id = _borrowAs(who, address(c), units, p);
    }

    function _loan(address who, uint256 units, uint256 p) internal returns (uint256) {
        return _loanOn(who, coll, record, units, p);
    }

    // ---- a netted fall: the collect stands the loss though no sync saw it ----

    /// @notice Run A's door row: a closing repay lands unsynced and nets a stranger's default, so no sync sees a fall and the deficit stays zero.
    /// @notice The door's collect still stands the loss, so its closing return books at once and an entrant after it takes none of it.
    function test_DoorBooked_ANettedDefaultsReturnStillBooksAtOnce() public {
        uint256 big = _loanOn(borrower, coll2, record2, 800_000e18, 400_000e6);
        _warpBy(1 days);
        uint256 small = _loan(stranger, 400e18, 200e6);
        _warpTo(read.loan(small).expiry);
        assertTrue(ace.isLiveLoan(big), "PREMISE: nobody has settled the big loan");
        uint256 gMark = vault.grossNav();
        uint256 debt = ace.debtOf(big);
        usdc.mint(borrower, debt);
        vm.startPrank(borrower);
        usdc.approve(address(ace), debt);
        ace.repay(big, debt);
        vm.stopPrank();
        vm.prank(stranger);
        ace.forceClose(small);
        assertGe(vault.grossNav(), gMark, "PREMISE: the income covers the fall, so gross never reads under the mark");
        assertGt(_collect(small), 0, "PREMISE: the door's collect took the pot");
        (uint256 booked,,) = _seized(address(coll));
        (uint256 deficit, uint256 burnt, bool stands) = _refill();
        assertTrue(stands, "the collect did not stand the netted loss");
        assertEq(deficit, 0, "PREMISE: no sync saw a fall");
        assertEq(burnt, 0, "PREMISE: no fall burnt a gain");
        assertEq(_hold(), 0, "a door vault stored a trough hold");
        _warpBy(VEST_W);
        assertEq(vault.unvested(), 0, "PREMISE: the income left over the fall has vested before the return");
        uint256 trough = vault.totalAssets();
        _give(address(coll), booked, true);
        assertEq(vault.unvested(), 0, "the closing return over a netted fall vests");
        assertEq(vault.totalAssets(), trough + booked, "the closing return over a netted fall did not book at once");
        _assertCleared("the closing return's sweep left the count standing");
        assertGt(vault.maxDeposit(bob), 0, "entry stayed shut after the closing return");
        uint256 shares = _lp(bob, ENTRY);
        _warpBy(VEST_W);
        vault.crank();
        uint256 out = vault.previewRedeem(shares);
        emit log_named_uint("entrant's worth a window after entering", out);
        assertLe(out, ENTRY, "the entrant took a share of the netted default's recovery");
        assertApproxEqAbs(out, ENTRY, 2, "the entrant is not worth its entry to two atoms");
    }

    // ---- B7-F1: the smallest default, fully recovered ----

    /// @notice A smallest default the door collects and returns whole books at once and opens entry at its return: the count has no materiality floor.
    function test_DoorBooked_AFullyRecoveredSmallestDefaultDoesNotHoldEntry() public {
        uint256 loanId = _loan(borrower, 20e18, 10e6);
        _warpTo(read.loan(loanId).expiry + 1);
        _collect(loanId);
        assertEq(_hold(), 0, "a smallest default stored a trough hold");
        uint256 trough = vault.totalAssets();
        (uint256 booked,,) = _seized(address(coll));
        _give(address(coll), booked, true);
        assertEq(lens.openSeized(address(vault)), 0, "premise: no key is open");
        assertEq(vault.unvested(), 0, "the smallest recovery vests");
        assertEq(vault.totalAssets(), trough + booked, "the smallest recovery did not book into NAV at once");
        assertEq(_hold(), 0, "the closing return stored a hold");
        assertGt(vault.maxDeposit(bob), 0, "a smallest recovery held entry");
        assertGt(_lp(bob, 1_000e6), 0, "a deposit refused in the return's own call");
    }

    // ---- LR-5: a saturated record still collects ----

    /// @notice A record already saturated at its width still takes a material collect: it books, opens the key and counts the fall.
    function test_DoorBooked_ASaturatedRecordStillCollectsAndCounts() public {
        uint256 loanId = _defaulted();
        bytes32 s = keccak256(abi.encode(address(coll), uint256(AceVaultFlows.ROOT) + SEIZED_SLOT_OFFSET));
        vm.store(address(vault), s, bytes32(uint256(type(uint184).max - 1)));
        uint256 navBefore = vault.totalAssets();
        _collect(loanId);
        uint256 trough = vault.totalAssets();
        (uint256 v, bool open,) = _seized(address(coll));
        assertEq(v, type(uint184).max, "the value saturates at the record's width");
        assertTrue(open, "the key opens");
        (uint256 deficit,, bool stands) = _refill();
        assertTrue(stands, "the collect's fall was not counted");
        assertEq(deficit, Math.saturatingSub(navBefore, trough), "the deficit is not the NAV the fall took");
    }

    // ---- T11, door: the vault's own extension over an uncovered request ----

    /// @dev A loan of most of the vault, on the wildcard collateral, whose holder approved the vault as title operator; a day old so a roll adds time.
    function _rollable() internal returns (uint256 loanId) {
        loanId = _loanOn(borrower, coll2, record2, 1_200_000e18, 600_000e6);
        address title = ace.POSITION_TITLE();
        vm.prank(borrower);
        IERC721(title).setApprovalForAll(address(vault), true);
        _warpBy(1 days);
    }

    function _extendFor(uint256 loanId) internal returns (bool ok, bytes memory err) {
        usdc.mint(borrower, 100_000e6);
        vm.prank(borrower);
        usdc.approve(address(vault), type(uint256).max);
        vm.prank(borrower);
        (ok, err) = address(dv).call(abi.encodeCall(IAceVaultDoor.extendFor, (loanId, type(uint256).max, 0, "", "")));
    }

    /// @notice While the key is open `extendFor` refuses a lengthening roll over an uncovered request, and after the closing return it still refuses.
    /// @notice A door vault stores no hold: entry reopens at the return, and the exit gate is never relaxed.
    function test_DoorBooked_AfterTheClosingReturnExtendForStillRefusesAnUncoveredRoll() public {
        uint256 a = _loan(stranger, 40_000e18, 20_000e6);
        _warpBy(3 days);
        uint256 honest = _rollable();
        uint256 all = vault.balanceOf(alice);
        vm.prank(alice);
        vault.requestExit(all);
        _warpTo(read.loan(a).expiry + 1);
        _collect(a);
        (,, bool stands) = _refill();
        assertTrue(stands, "premise: the collect counted the fall over the open key");
        uint256 snap = vm.snapshotState();
        (bool ok, bytes memory err) = _extendFor(honest);
        assertFalse(ok, "while the key is open, the uncovered request did not refuse the roll");
        assertEq(bytes4(err), IAceVaultDoor.RequestsOutweighIdle.selector, "the exit gate is what refused");
        vm.revertToState(snap);
        (uint256 booked,,) = _seized(address(coll));
        _give(address(coll), booked, true);
        assertEq(_hold(), 0, "a door vault's closing return stored a trough hold");
        assertGt(vault.maxDeposit(bob), 0, "entry stayed shut after the closing return");
        assertGt(vault.previewRedeem(all), vault.idle(), "premise: the request still outweighs idle");
        (ok, err) = _extendFor(honest);
        assertFalse(ok, "after the closing return the uncovered request admitted the vault's own roll");
        assertEq(bytes4(err), IAceVaultDoor.RequestsOutweighIdle.selector, "the exit gate is what refused");
    }

    // ---- an exempted door key over an uncovered request ----

    /// @dev Loan `a` defaults to the door and its fall is counted; the guardian exempts its key and a crank's sync clears the count, the key still open.
    function _exemptedKey() internal returns (uint256 honest) {
        uint256 a = _loan(stranger, 40_000e18, 20_000e6);
        _warpBy(3 days);
        honest = _rollable();
        uint256 all = vault.balanceOf(alice);
        vm.prank(alice);
        vault.requestExit(all);
        _warpTo(read.loan(a).expiry + 1);
        _collect(a);
        (,, bool stands) = _refill();
        assertTrue(stands, "premise: the collect counted the fall over the open key");
        (, uint256 settled) = ace.lenderUnresolved(address(vault), address(usdc));
        vm.prank(guardian);
        vault.exemptDeadPots(settled);
        vault.crank();
        assertEq(_hold(), 0, "premise: the exemption stored a trough hold on a door vault");
        _assertCleared("premise: a sync over the exempted key left the count standing");
        assertEq(lens.openSeized(address(vault)), 1, "premise: the exempted key is still open");
        assertGt(vault.maxDeposit(bob), 0, "premise: entry is open over the exempted key");
        assertGt(vault.previewRedeem(all), vault.idle(), "premise: the request still outweighs idle");
    }

    function _hubRoll(uint256 loanId) internal returns (bool ok, bytes memory err) {
        _fundFee(borrower);
        vm.prank(borrower);
        (ok, err) = address(ace).call(abi.encodeCall(ace.extend, (loanId, 0, "")));
    }

    /// @notice With entry open over an exempted key, a lengthening roll over an uncovered request is refused at the hub and by `extendFor` alike.
    /// @notice The hub's `extend` asks the vault's `admitsExtension`, which no exemption and no door return relaxes.
    function test_DoorBooked_AnExemptedKeyRefusesAnUncoveredRollAtTheHubAndByExtendFor() public {
        uint256 honest = _exemptedKey();
        uint256 snap = vm.snapshotState();
        (bool ok, bytes memory err) = _hubRoll(honest);
        assertFalse(ok, "the hub admitted a lengthening roll over an uncovered request");
        assertEq(bytes4(err), PolicyRefused.selector, "the vault's roll policy is not what refused");
        vm.revertToState(snap);
        (ok, err) = _extendFor(honest);
        assertFalse(ok, "the vault's own roll was admitted over an uncovered request");
        assertEq(bytes4(err), IAceVaultDoor.RequestsOutweighIdle.selector, "the exit gate is what refused");
    }
}
