// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import {MockERC20} from "../../mocks/MockERC20.sol";
import {MockStakeVault} from "../../mocks/MockStakeVault.sol";
import {AceFixtures} from "../../utils/AceFixtures.sol";
import {AceReader} from "../../utils/AceReader.sol";
import {VaultLens} from "../../utils/VaultLens.sol";
import {VaultSeed} from "../../utils/VaultSeed.sol";
import {AceVault} from "../../../src/vault/AceVault.sol";
import {CapListing, ProductConfig} from "../../../src/vault/libraries/AceVaultCaps.sol";
import {AceVaultFlows, VaultConfig} from "../../../src/vault/libraries/AceVaultFlows.sol";
import {AceVaultInKind} from "../../../src/vault/libraries/AceVaultInKind.sol";
import {IAceVaultDoor} from "../../../src/interfaces/IAceVaultDoor.sol";
import {VaultMode} from "../../../src/interfaces/IVaultTerms.sol";
import {AceVaultBaseRig} from "./AceVaultBaseRig.sol";
import {AceVaultDoorRig, MockDoor} from "./AceVaultDoorRig.sol";
import {MockTerms} from "./MockTerms.sol";
import {TrackerReadsProbe} from "./TrackerReadsProbe.sol";

/// @notice The two lens views this suite reads beside the shared lens surface.
interface IRecoveriesLens {
    function exitForfeitsPocket(address vault) external view returns (bool);
    function entryGate(address vault) external view returns (bytes4 reason, uint256 until);
}

/// @notice The tracker's raw words, read by `extsload` at the in-kind layout's offsets, for any vault.
/// @dev The offsets are restated here, never taken from `AceVaultTrackerReads`, so the suite checks the library against the layout.
abstract contract TrackerWords is AceVaultBaseRig {
    uint256 internal constant RECOVERIES = VaultMode.RECOVERIES;
    bytes4 internal constant NO_EXEMPTION = AceVault.RecoveriesNoExemption.selector;
    uint256 internal constant RECOVERIES_WORD = 0; // offsets from the tracker's root
    uint256 internal constant TRACKED_SUPPLY = 5;
    uint256 internal constant CLOCK = 6;
    uint256 internal constant BATCHES = 7;
    uint256 internal constant HOLDERS = 8;

    /// @dev The tracker word at `offset` from its root on `v`.
    function _trackerWord(address v, uint256 offset) internal view returns (uint256) {
        return _raw(v, bytes32(uint256(AceVaultInKind.ROOT) + offset));
    }

    /// @dev One raw word of `v`.
    function _raw(address v, bytes32 slot) internal view returns (uint256) {
        bytes32[] memory s = new bytes32[](1);
        s[0] = slot;
        return uint256(AceVault(v).extsload(s)[0]);
    }

    /// @dev The batch count and the open batch's block on `v`, zero for none open.
    function _batchClock(address v) internal view returns (uint256 count, uint256 foldBlock) {
        uint256 w = _trackerWord(v, CLOCK);
        return (uint48(w), uint48(w >> 48));
    }

    /// @dev Batch `k`'s stored block and supply on `v`; zero supply while it has not folded.
    function _batch(address v, uint256 k) internal view returns (uint256 at, uint256 supply) {
        uint256 w = _raw(v, keccak256(abi.encode(k, bytes32(uint256(AceVaultInKind.ROOT) + BATCHES))));
        return (uint48(w), w >> 48);
    }

    /// @dev How many checkpoints `holder`'s tracked balance carries on `v`.
    function _checkpoints(address v, address holder) internal view returns (uint256) {
        return _raw(v, keccak256(abi.encode(holder, bytes32(uint256(AceVaultInKind.ROOT) + HOLDERS))));
    }

    /// @dev A probe exposing the tracker reads.
    function _reads() internal returns (TrackerReadsProbe) {
        return new TrackerReadsProbe();
    }
}

/// @title AceVaultRecoveriesMode
/// @notice The recoveries bit at deploy: it needs a door and refuses in kind, writes the recoveries word in its own mode alone, and keeps a year's rail.
contract AceVaultRecoveriesModeTest is TrackerWords {
    /// @dev A MockDoor naming the vault's address-to-be when `withDoor`, then MockTerms answering it and `flags`, the seed funded there.
    function _stage(ProductConfig memory pc, uint256 flags, bool withDoor) internal returns (ProductConfig memory, address predicted) {
        predicted = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + (withDoor ? 2 : 1));
        address d = withDoor ? address(new MockDoor(predicted)) : address(0);
        MockTerms t = new MockTerms(predicted, address(ace));
        t.setMode(d, flags);
        pc.terms = address(t);
        VaultSeed.fund(_cfg(), predicted);
        return (pc, predicted);
    }

    /// @dev The vault `_stage` sets up.
    function _build(ProductConfig memory pc, uint256 flags, bool withDoor) internal returns (AceVault v) {
        address predicted;
        (pc, predicted) = _stage(pc, flags, withDoor);
        v = new AceVault(_cfg(), pc, _listing(predicted, _caps(UNCAPPED, 0, UNCAPPED)), "Recoveries", "cVLT");
        assertEq(address(v), predicted, "rig: the vault landed off its predicted address");
    }

    /// @dev Expect the vault `_stage` sets up to refuse `sel`.
    function _expectBuildRevert(ProductConfig memory pc, uint256 flags, bool withDoor, bytes4 sel) internal {
        address predicted;
        (pc, predicted) = _stage(pc, flags, withDoor);
        CapListing[] memory c = _listing(predicted, _caps(UNCAPPED, 0, UNCAPPED));
        vm.expectRevert(sel);
        new AceVault(_cfg(), pc, c, "Recoveries", "cVLT");
    }

    /// @notice The recoveries bit is the second, one past in kind, and the build serves exactly the two.
    function test_TheRecoveriesBitIsTheSecond() public pure {
        assertEq(VaultMode.RECOVERIES, 1 << 1, "the recoveries bit is not the second");
        assertEq(VaultMode.KNOWN, VaultMode.IN_KIND | VaultMode.RECOVERIES, "the build serves other bits");
    }

    /// @notice The recoveries bit with no door refuses `ModeUnbuilt`: recoveries is a door mode, and without a door its pocket has no keeper.
    function testRevert_TheRecoveriesBitWithNoDoorRefusesModeUnbuilt() public {
        _expectBuildRevert(_pc(), RECOVERIES, false, AceVault.ModeUnbuilt.selector);
    }

    /// @notice The recoveries bit beside in kind refuses: with a door `DoorNotBound`, as in kind takes none; with none `ModeUnbuilt`, as recoveries needs one.
    function testRevert_TheRecoveriesBitBesideInKindRefuses() public {
        _expectBuildRevert(_pc(), RECOVERIES | VaultMode.IN_KIND, true, IAceVaultDoor.DoorNotBound.selector);
        _expectBuildRevert(_pc(), RECOVERIES | VaultMode.IN_KIND, false, AceVault.ModeUnbuilt.selector);
    }

    /// @notice The recoveries bit with a bound door deploys door mode on it, out of kind, and writes the recoveries word.
    function test_TheRecoveriesBitWithADoorDeploysAndWritesTheWord() public {
        AceVault v = _build(_pc(), RECOVERIES, true);
        assertTrue(v.DOOR() != address(0), "the recoveries vault names no door");
        assertFalse(v.IN_KIND(), "the recoveries vault is in kind");
        assertEq(_trackerWord(address(v), RECOVERIES_WORD), 1, "the recoveries word is not written");
    }

    /// @notice Every other mode leaves the recoveries word zero: hub-ask, a plain door, and in kind.
    function test_TheWordIsWrittenInRecoveriesModeAlone() public {
        assertEq(_trackerWord(address(vault), RECOVERIES_WORD), 0, "a hub-ask vault wrote the recoveries word");
        assertEq(_trackerWord(address(_build(_pc(), 0, true)), RECOVERIES_WORD), 0, "a plain door vault wrote the recoveries word");
        AceVault k = _build(_pc(), VaultMode.IN_KIND, false);
        assertTrue(k.IN_KIND(), "premise: the in-kind vault is in kind");
        assertEq(_trackerWord(address(k), RECOVERIES_WORD), 0, "an in-kind vault wrote the recoveries word");
    }

    /// @notice A recoveries vault keeps the ordinary year-long rail, not in kind's thirty days, and refuses a second past it.
    function test_TheRecoveriesVaultKeepsTheYearRail() public {
        ProductConfig memory pc = _pc();
        pc.maxTenor = 365 days;
        AceVault v = _build(pc, RECOVERIES, true);
        assertEq(v.MAX_TENOR(), 365 days, "the recoveries vault did not take a year's rail");
        pc = _pc();
        pc.maxTenor = 365 days + 1;
        _expectBuildRevert(pc, RECOVERIES, true, AceVault.TenorRailOutOfBounds.selector);
        pc = _pc();
        pc.maxTenor = 365 days;
        _expectBuildRevert(pc, VaultMode.IN_KIND, false, AceVault.TenorRailOutOfBounds.selector);
    }

    /// @notice The tracker reads see the word: true on a recoveries vault, false on a plain door vault.
    function test_TheTrackerReadsSeeTheWord() public {
        TrackerReadsProbe r = _reads();
        assertTrue(r.recoveriesOf(address(_build(_pc(), RECOVERIES, true))), "the reads missed the recoveries word");
        assertFalse(r.recoveriesOf(address(_build(_pc(), 0, true))), "the reads saw a word on a plain door vault");
    }

    /// @notice A hub-ask vault's exemption still marks the trough over an unsold pot whose fall no sync has seen, as the forward always did.
    function test_AHubAskExemptionStillMarksTheTrough() public {
        uint256 id = _borrow();
        _warpTo(read.loan(id).expiry + 1);
        vm.prank(stranger);
        ace.forceClose(id);
        (uint256 u, uint256 s) = ace.lenderUnresolved(address(vault), address(usdc));
        assertEq(u, 1, "premise: the pot stands unsold at the hub");
        assertLt(vault.grossNav(), _raw(address(vault), bytes32(uint256(AceVaultFlows.ROOT) + 1)), "premise: no sync has seen the fall");
        vm.expectEmit(address(vault));
        emit AceVault.DeadPotsExempted(u, s);
        vm.prank(guardian);
        vault.exemptDeadPots(s);
        assertEq(uint48(_raw(address(vault), bytes32(uint256(AceVaultFlows.ROOT) + 2)) >> 200), type(uint48).max, "the exemption marked no trough");
        assertEq(_raw(address(vault), bytes32(uint256(AceVaultFlows.ROOT) + 5)), s, "the exemption stored another count");
    }
}

/// @notice The door rig with the vault's mode its flags: a MockDoor bound as the door, the terms answering `_flags`.
abstract contract RecoveriesDoorRig is AceVaultDoorRig, TrackerWords {
    IRecoveriesLens internal rlens;
    uint256 internal _blk; // the test's block, kept in storage so a roll is never read stale
    address internal carol = address(0xCA201);
    address internal dave = address(0xDA7E);

    /// @dev The mode bits the rig's terms answer.
    function _flags() internal pure virtual returns (uint256);

    function setUp() public virtual override(AceVaultBaseRig, AceVaultDoorRig) {
        _warpTo(1_000_000);
        usdc = new MockERC20("USD Coin", "USDC", 6);
        coll = new MockStakeVault(42);
        (ace, pm) = AceFixtures.newAceWithEscrow(AceFixtures.TREASURY);
        read = new AceReader(address(ace));
        lens = VaultLens.deploy();
        rlens = IRecoveriesLens(address(lens));
        record = _record(address(coll));
        (vault, terms, door) = _deployFlagged(_cfg(), _pc(), _caps(ROW, UNCAPPED, UNCAPPED), _flags());
        dv = IAceVaultDoor(address(vault));
        _setDoorTerms(address(coll), record);
        _lp(alice, LP_CASH);
        _blk = block.number;
    }

    /// @dev The door rig's `_deployDoor`, its MockTerms answering `flags` beside the MockDoor.
    function _deployFlagged(VaultConfig memory cfg, ProductConfig memory pc, uint192[3] memory c, uint256 flags)
        internal
        returns (AceVault v, MockTerms t, MockDoor d)
    {
        address predicted = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 2);
        d = new MockDoor(predicted);
        t = new MockTerms(predicted, address(ace));
        t.setMode(address(d), flags);
        pc.terms = address(t);
        VaultSeed.fund(cfg, predicted);
        v = new AceVault(cfg, pc, _listing(predicted, c), "Recoveries", "cVLT");
        assertEq(address(v), predicted, "rig: the vault landed off its predicted address");
    }

    /// @dev Advance one block, never backwards.
    function _nextBlock() internal {
        if (block.number > _blk) _blk = block.number;
        _blk += 1;
        vm.roll(_blk);
    }

    /// @dev `n` loans of the rig's ask, then the clock past their shared expiry, so each is collectable.
    function _loans(uint256 n) internal returns (uint256[] memory ids) {
        ids = new uint256[](n);
        for (uint256 i; i < n; ++i) {
            ids[i] = _borrow();
        }
        _warpTo(read.loan(ids[n - 1]).expiry + 1);
    }

    /// @dev The door collects `id` and closes its key at once, as a recoveries door does.
    function _collectAndClose(uint256 id) internal {
        _collect(id);
        _give(address(coll), 0, true);
    }

    /// @dev Entry is shut for `who` by the fold gate: both max views read zero and a deposit and a mint refuse `InventoryUnsold`.
    function _expectFoldShut(address who) internal {
        assertEq(vault.maxDeposit(who), 0, "maxDeposit advertised an entry the fold block shuts");
        assertEq(vault.maxMint(who), 0, "and so did maxMint");
        usdc.mint(who, 2_000e6);
        vm.startPrank(who);
        usdc.approve(address(vault), 2_000e6);
        vm.expectRevert(AceVault.InventoryUnsold.selector);
        vault.deposit(1_000e6, who);
        vm.expectRevert(AceVault.InventoryUnsold.selector);
        vault.mint(1e9, who);
        vm.stopPrank();
    }

    /// @dev `who`'s tracked balance through the lens.
    function _tracked(address who) internal view returns (uint256) {
        return lens.trackedOf(address(vault), who);
    }
}

/// @title AceVaultRecoveries
/// @notice A recoveries vault: the tracker checkpoints every share move, the door's collect opens a batch at its block with no payouts, entry shuts
/// @notice for the rest of that block while exits stay open, the next tracker step folds it, and the guardian's exemption is refused.
contract AceVaultRecoveriesTest is RecoveriesDoorRig {
    function _flags() internal pure override returns (uint256) {
        return RECOVERIES;
    }

    // ---- the tracker ----

    /// @notice Every share move is checkpointed: the entry, a transfer in a later block, and an escrow, which stays its holder's.
    function test_TheTrackerCheckpointsEveryShareMove() public {
        uint256 a0 = vault.balanceOf(alice);
        assertEq(_tracked(alice), a0, "the entry was not tracked");
        assertEq(lens.trackedSupply(address(vault)), a0, "the tracked supply is not the entry: the seed is never tracked");
        _nextBlock();
        vm.prank(alice);
        vault.transfer(bob, a0 / 3);
        assertEq(_tracked(alice), a0 - a0 / 3, "the sender's checkpoint did not fall");
        assertEq(_tracked(bob), a0 / 3, "the receiver's checkpoint did not rise");
        assertEq(lens.trackedSupply(address(vault)), a0, "a transfer moved the tracked supply");
        assertEq(_checkpoints(address(vault), alice), 2, "the sender carries one checkpoint per block it moved in");
        vm.prank(bob);
        vault.requestExit(a0 / 3);
        assertEq(vault.balanceOf(bob), 0, "premise: the escrow left bob's balance");
        assertEq(_tracked(bob), a0 / 3, "an escrow left its holder's tracked balance");
    }

    // ---- the collect's batch ----

    /// @notice Two collects in one block share one batch at that block, and a collect in a later block folds it on the supply its block ended with.
    function test_TwoCollectsInOneBlockShareABatchAndALaterOneFoldsIt() public {
        uint256[] memory ids = _loans(3);
        _nextBlock();
        uint256 b = _blk;
        _collectAndClose(ids[0]);
        _collectAndClose(ids[1]);
        (uint256 count, uint256 foldBlock) = _batchClock(address(vault));
        assertEq(count, 1, "two collects in one block opened two batches");
        assertEq(foldBlock, b, "the batch is not open at the collects' block");
        (uint256 at, uint256 supply) = _batch(address(vault), 1);
        assertEq(at, b, "the batch's block is not the collects'");
        assertEq(supply, 0, "the batch folded inside its own block");
        uint256 endOfB = lens.trackedSupply(address(vault));
        _nextBlock();
        _collectAndClose(ids[2]);
        (at, supply) = _batch(address(vault), 1);
        assertEq(supply, endOfB, "the later collect did not fold the batch on its block's supply");
        assertEq(at, b, "the fold moved the batch's block");
        (count, foldBlock) = _batchClock(address(vault));
        assertEq(count, 2, "the later collect opened no batch of its own");
        assertEq(foldBlock, _blk, "the second batch is not open at its block");
    }

    /// @notice A collect that hands over nothing opens no batch, so it shuts no entry: a repaid loan yields zero units.
    function test_ACollectOfNothingOpensNoBatch() public {
        uint256 repaid = _borrow();
        usdc.mint(borrower, 2 * PRINCIPAL);
        vm.startPrank(borrower);
        usdc.approve(address(ace), type(uint256).max);
        ace.repay(repaid, type(uint256).max);
        vm.stopPrank();
        _nextBlock();
        assertEq(_collect(repaid), 0, "premise: a repaid loan yields nothing");
        (uint256 count,) = _batchClock(address(vault));
        assertEq(count, 0, "a collect of nothing opened a batch");
        assertGt(_lp(bob, 1_000e6), 0, "a collect of nothing shut entry");
    }

    // ---- the fold gate: entry shut in the collect's block, exits open ----

    /// @notice In the collect's block deposit and mint refuse and the max views read zero, while withdraw, redeem and requestExit land.
    /// @notice The next block opens entry again; the lens names the gate in the block and none after.
    function test_TheCollectsBlockShutsEntryAndLeavesExitsOpen() public {
        uint256 id = _loans(1)[0];
        _lp(bob, 100_000e6);
        _nextBlock();
        _collectAndClose(id);
        assertEq(lens.openSeized(address(vault)), 0, "premise: the key is closed, so only the fold gate can shut entry");
        _expectFoldShut(carol);
        (bytes4 why,) = rlens.entryGate(address(vault));
        assertEq(why, AceVault.InventoryUnsold.selector, "the lens missed the fold gate");
        uint256 before = vault.balanceOf(alice);
        vm.startPrank(alice);
        assertGt(vault.withdraw(1_000e6, alice, alice), 0, "a withdraw in the collect's block did not land");
        assertGt(vault.redeem(1e12, alice, alice), 0, "a redeem in the collect's block did not land");
        vault.requestExit(1e12);
        vm.stopPrank();
        assertLt(vault.balanceOf(alice), before, "premise: the exits moved alice's shares");
        _nextBlock();
        (why,) = rlens.entryGate(address(vault));
        assertEq(why, bytes4(0), "the lens still names a gate the block after");
        assertGt(vault.maxDeposit(carol), 0, "maxDeposit stayed shut the block after");
        assertGt(vault.maxMint(carol), 0, "and so did maxMint");
        assertGt(_lp(carol, 1_000e6), 0, "entry did not open the block after");
    }

    // ---- the exemption ----

    /// @notice The guardian's exemption refuses in recoveries mode with its own error, the guardian check first, whatever count it names.
    function testRevert_TheExemptionRefusesInRecoveriesMode() public {
        uint256 id = _loans(1)[0];
        _nextBlock();
        _collect(id);
        (, uint256 s) = ace.lenderUnresolved(address(vault), address(usdc));
        vm.prank(stranger);
        vm.expectRevert(AceVault.NotGuardian.selector);
        vault.exemptDeadPots(s);
        vm.prank(guardian);
        vm.expectRevert(NO_EXEMPTION);
        vault.exemptDeadPots(s);
        vm.prank(guardian);
        vm.expectRevert(NO_EXEMPTION);
        vault.exemptDeadPots(s + 1);
        assertEq(_raw(address(vault), bytes32(uint256(AceVaultFlows.ROOT) + 5)), 0, "the refused exemption stored a count");
    }

    // ---- the tracker reads and the lens ----

    /// @notice The reads agree with the hand and the lens across a transfer in the collect's block, then an entry and an exit in the next.
    function test_TheTrackerReadsAgreeWithTheHandAndTheLens() public {
        TrackerReadsProbe r = _reads();
        uint256 bob0 = _lp(bob, 100_000e6);
        uint256 id = _loans(1)[0];
        (uint256 k, uint256 at) = r.batchOf(address(vault));
        assertEq(k + at, 0, "a vault with no collect reads a batch");
        _nextBlock();
        uint256 b = _blk;
        _collectAndClose(id);
        (k, at) = r.batchOf(address(vault));
        assertEq(k, 1, "the reads missed the collect's batch");
        assertEq(at, b, "the reads put the batch at another block");
        uint256 supply;
        (at, supply) = r.supplyAt(address(vault), 1);
        assertEq(supply, 0, "a batch read a supply inside its own block");
        uint256 moved = vault.balanceOf(alice) / 4;
        vm.prank(alice);
        vault.transfer(carol, moved);
        uint256 alice0 = vault.balanceOf(alice);
        uint256 endOfB = alice0 + moved + bob0;
        assertEq(lens.trackedSupply(address(vault)), endOfB, "premise: the holders are the whole tracked supply");
        _nextBlock();
        (at, supply) = r.supplyAt(address(vault), 1);
        (, uint256 stored) = _batch(address(vault), 1);
        assertEq(stored, 0, "premise: no step has folded the batch yet");
        assertEq(supply, endOfB, "an unfolded batch did not read the supply its block ended with");
        assertEq(at, b, "and its block");
        _lp(dave, 50_000e6);
        vm.prank(bob);
        vault.redeem(bob0 / 2, bob, bob);
        (, stored) = _batch(address(vault), 1);
        assertEq(stored, endOfB, "premise: the entry folded the batch");
        (at, supply) = r.supplyAt(address(vault), 1);
        assertEq(supply, endOfB, "a folded batch reads another supply");
        assertEq(r.balanceAt(address(vault), alice, b), alice0, "the sender's balance at the block");
        assertEq(r.balanceAt(address(vault), carol, b), moved, "the receiver's balance at the block");
        assertEq(r.balanceAt(address(vault), bob, b), bob0, "an exit the block after moved the balance at the block");
        assertEq(r.balanceAt(address(vault), dave, b), 0, "an entry the block after had a balance at the block");
        assertEq(r.balanceAt(address(vault), alice, b - 1), alice0 + moved, "the sender's balance before the block");
        assertEq(r.balanceAt(address(vault), carol, b - 1), 0, "the receiver's balance before the block");
        address[4] memory hs = [alice, bob, carol, dave];
        for (uint256 i; i < hs.length; ++i) {
            assertEq(r.balanceAt(address(vault), hs[i], _blk), _tracked(hs[i]), "the reads disagree with the lens now");
        }
    }

    /// @notice An exit forfeits the pocket in the two windows of the ruled gap: from the hub's settle to the collect, and the collect's block.
    function test_ExitForfeitsPocketInTheWindowsAlone() public {
        assertFalse(rlens.exitForfeitsPocket(address(vault)), "nothing unsold and no batch open");
        uint256 id = _loans(1)[0];
        _nextBlock();
        vm.prank(stranger);
        ace.forceClose(id);
        assertTrue(rlens.exitForfeitsPocket(address(vault)), "between the hub's settle and the collect");
        _collect(id);
        assertTrue(rlens.exitForfeitsPocket(address(vault)), "with the key open at the door");
        _give(address(coll), 0, true);
        assertTrue(rlens.exitForfeitsPocket(address(vault)), "in the collect's block");
        _nextBlock();
        assertFalse(rlens.exitForfeitsPocket(address(vault)), "the block after the collect");
    }
}

/// @title AceVaultRecoveriesPlainDoor
/// @notice CONTROL: a plain door vault on the same rig tracks nothing, its collect opens no batch, and its exemption lands as the forward always did.
contract AceVaultRecoveriesPlainDoorTest is RecoveriesDoorRig {
    function _flags() internal pure override returns (uint256) {
        return 0;
    }

    /// @notice No share move is tracked, the collect opens no batch, and a closed key opens entry in the collect's own block.
    function test_APlainDoorVaultTracksNothingAndShutsNoBlock() public {
        assertEq(_tracked(alice), 0, "a plain door vault tracked an entry");
        assertEq(lens.trackedSupply(address(vault)), 0, "and counted a tracked supply");
        uint256 id = _loans(1)[0];
        _nextBlock();
        _collectAndClose(id);
        (uint256 count, uint256 foldBlock) = _batchClock(address(vault));
        assertEq(count + foldBlock, 0, "a plain door collect opened a batch");
        assertFalse(rlens.exitForfeitsPocket(address(vault)), "a plain door vault with its key closed reads a forfeit");
        assertGt(_lp(bob, 1_000e6), 0, "a plain door vault shut entry in the collect's block");
    }

    /// @notice The exemption lands for the guardian, says so, and refuses `PotsMoved` on a count it did not see.
    function test_APlainDoorExemptionLandsAndRefusesAMovedCount() public {
        uint256 id = _loans(1)[0];
        _nextBlock();
        _collect(id);
        (uint256 u, uint256 s) = ace.lenderUnresolved(address(vault), address(usdc));
        vm.prank(guardian);
        vm.expectRevert(abi.encodeWithSelector(AceVault.PotsMoved.selector, s));
        vault.exemptDeadPots(s + 1);
        vm.expectEmit(address(vault));
        emit AceVault.DeadPotsExempted(u, s);
        vm.prank(guardian);
        vault.exemptDeadPots(s);
        assertEq(_raw(address(vault), bytes32(uint256(AceVaultFlows.ROOT) + 5)), s, "the exemption stored another count");
        assertGt(_lp(bob, 1_000e6), 0, "the exemption did not open entry over the open key");
    }
}
