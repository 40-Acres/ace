// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import {Vm} from "forge-std/Vm.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {MockStakeVault} from "../mocks/MockStakeVault.sol";
import {MockPersistenceRecord} from "../mocks/MockPersistenceRecord.sol";
import {IAceVaultLens} from "../utils/VaultLens.sol";
import {Ace} from "../../src/ace/hub/Ace.sol";
import {MarketParams} from "../../src/ace/hub/Types.sol";
import {AceVault} from "../../src/vault/AceVault.sol";
import {AceVaultFlows, BorrowRequest, Terms} from "../../src/vault/libraries/AceVaultFlows.sol";
import {IAceVaultDoor} from "../../src/interfaces/IAceVaultDoor.sol";
import {AceVaultDoorRig, MockDoor} from "../curator/vault/AceVaultDoorRig.sol";
import {MockTerms} from "../curator/vault/MockTerms.sol";

/// @dev The lens view the handler holds against the vault's own `maxDeposit`.
interface IRefillGateLens {
    function entryGate(address vault) external view returns (bytes4 reason, uint256 until);
}

/// @notice What the handler drives: the door-mode vault, its product and door, the hub, the asset, the lens and the two privileged keys.
struct RefillWiring {
    AceVault vault;
    MockTerms terms;
    MockDoor door;
    Ace ace;
    MockERC20 usdc;
    IAceVaultLens lens;
    address curator;
    address guardian;
}

/// @notice Drives a door-mode vault through loans, settles, collects, returns under any key, write-offs, exemptions, entries, exits and income.
/// @notice After every verb it reads the refill's word, the trough hold and the entry gate.
/// @dev Every verb is bounded and wrapped, so a refusal is a skipped step; a property breach is counted, never reverted, so a campaign shows it.
contract RefillHandler {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));
    address private constant BORROWER = address(0xB0BA);
    address private constant LP = address(0xC0FFEE);
    address private constant STRANGER = address(0x5EE);
    address private constant UNKNOWN = address(0x1234); // a key no market names, which no collect can open
    uint256 private constant REFILL = 11; // the refill's word, at its offset from `ace.curatorvault`

    RefillWiring internal w;
    address[3] public keys;
    MarketParams[2] internal _markets;
    uint256[] public loans;

    bool public entrySinceZero; // ghost: a deposit or mint landed since the count was last seen zero
    uint256 public entryWhileStanding; // property: the count stood while a landed entry was in the ghost
    uint256 public entryLeftACount; // property: a landed entry left a deficit, a burnt count or the flag
    uint256 public holdWritten; // property: a verb left a nonzero trough hold on a door vault
    uint256 public exemptionWroteHold; // property: the guardian's exemption left a trough hold
    uint256 public countWithoutFlag; // property: a deficit or a burnt count with no loss standing
    uint256 public gateDisagrees; // property: the lens named no reason while maxDeposit read shut, or the reverse
    uint256 public collectLeftNoLoss; // property: a collect booked a pot, no exemption covered it, and no loss stood after

    uint256 public standingSeen; // coverage: verbs that ended with a loss standing
    uint256 public entries; // coverage: deposits and mints that landed
    uint256 public entriesOverAClearedCount; // coverage: entries whose own sync cleared a standing count
    uint256 public entryRefusedWhileStanding; // coverage: entries refused while a loss stood
    uint256 public exemptionsOverAnUnsyncedFall; // coverage: exemptions landing over a fall no sync had seen, where hub-ask would mark
    uint256 public refillsWhileStanding; // coverage: returns of cash while a loss stood
    uint256 public nettedCollects; // coverage: collects booking a pot whose fall unseen income had netted, so no sync counted it

    constructor(RefillWiring memory wiring, MarketParams memory m0, MarketParams memory m1) {
        w = wiring;
        (_markets[0], _markets[1]) = (m0, m1);
        keys = [m0.collateral, m1.collateral, UNKNOWN];
    }

    /// @dev Every verb ends by reading the properties.
    modifier observed() {
        _;
        _after();
    }

    // ---- reads ----

    function _word(uint256 k) private view returns (uint256) {
        bytes32[] memory s = new bytes32[](1);
        s[0] = bytes32(uint256(AceVaultFlows.ROOT) + k);
        return uint256(w.vault.extsload(s)[0]);
    }

    function _count() private view returns (uint256 deficit, uint256 burnt, bool stands) {
        uint256 word = _word(REFILL);
        (deficit, burnt, stands) = (uint120(word), uint120(word >> 120), (word >> 240) & 1 != 0);
    }

    function _stands() private view returns (bool stands) {
        (,, stands) = _count();
    }

    function _hold() private view returns (uint48) {
        return uint48(_word(2) >> 200);
    }

    function _bound(uint256 x, uint256 lo, uint256 hi) private pure returns (uint256) {
        if (hi <= lo) return lo;
        return lo + (x % (hi - lo + 1));
    }

    /// @dev The properties after a verb, and the ghost they read.
    function _after() private {
        (uint256 deficit, uint256 burnt, bool stands) = _count();
        if (_hold() != 0) holdWritten++;
        if (!stands && (deficit != 0 || burnt != 0)) countWithoutFlag++;
        if (stands) {
            standingSeen++;
            if (entrySinceZero) entryWhileStanding++;
        } else {
            entrySinceZero = false;
        }
        (bytes4 reason,) = IRefillGateLens(address(w.lens)).entryGate(address(w.vault));
        if ((reason == bytes4(0)) != (w.vault.maxDeposit(LP) > 0)) gateDisagrees++;
    }

    /// @dev A landed entry: it joins the ghost, and its own sync must have left no count.
    function _entered(bool standingBefore) private {
        entries++;
        entrySinceZero = true;
        if (standingBefore) entriesOverAClearedCount++;
        (uint256 deficit, uint256 burnt, bool stands) = _count();
        if (stands || deficit != 0 || burnt != 0) entryLeftACount++;
    }

    function _refused(bool standingBefore, bytes memory err) private {
        if (standingBefore && err.length >= 4 && bytes4(err) == AceVault.InventoryUnsold.selector) entryRefusedWhileStanding++;
    }

    // ---- verbs ----

    function borrow(uint256 which, uint256 principal) public observed {
        uint256 free = w.vault.lendable();
        if (free < 10e6) return;
        principal = _bound(principal, 10e6, free < 5_000e6 ? free : 5_000e6);
        MarketParams memory m = _markets[which % 2];
        uint256 units = principal * 4e12;
        w.terms.setTerms(m, Terms({units: units, principal: principal, tenor: 0, minBufferWad: 0}));
        MockStakeVault(m.collateral).mint(BORROWER, units);
        vm.prank(BORROWER);
        MockStakeVault(m.collateral).approve(address(w.vault), units);
        vm.prank(BORROWER);
        try w.vault.borrow(BorrowRequest(m.collateral, units, principal, 0, 0, 0, 0), "", "") returns (uint256 id) {
            loans.push(id);
        } catch {}
    }

    function repay(uint256 i) public observed {
        if (loans.length == 0) return;
        uint256 id = loans[i % loans.length];
        if (w.ace.isClosed(id)) return;
        uint256 debt = w.ace.debtOf(id);
        w.usdc.mint(BORROWER, debt);
        vm.prank(BORROWER);
        w.usdc.approve(address(w.ace), debt);
        vm.prank(BORROWER);
        try w.ace.repay(id, debt) {} catch {}
    }

    function warp(uint256 secs) public observed {
        vm.warp(vm.getBlockTimestamp() + _bound(secs, 1 hours, 4 days));
        vm.roll(vm.getBlockNumber() + 1);
    }

    /// @dev A stranger settles a loan past its expiry, and no sync sees the fall until the next verb that runs one.
    function forceClose(uint256 i) public observed {
        if (loans.length == 0) return;
        vm.prank(STRANGER);
        try w.ace.forceClose(loans[i % loans.length]) {} catch {}
    }

    /// @dev A collect that books a pot no exemption covers must leave the loss standing, even when unseen income netted its fall away.
    function collect(uint256 i) public observed {
        if (loans.length == 0) return;
        uint256[] memory ids = new uint256[](1);
        ids[0] = loans[i % loans.length];
        bool netted = w.vault.grossNav() >= _word(1);
        try w.door.collect(ids) returns (uint256[] memory out) {
            if (out[0] == 0) return;
            (, uint256 settled) = w.ace.lenderUnresolved(address(w.vault), address(w.usdc));
            if (settled == _word(5)) return; // an exemption still covers the goods, so the collect's own sync clears the count
            if (!_stands()) collectLeftNoLoss++;
            (uint256 deficit,,) = _count();
            if (netted && deficit == 0) nettedCollects++;
        } catch {}
    }

    function giveBack(uint256 key, uint256 cash, bool closes) public observed {
        cash = _bound(cash, 0, 20_000e6);
        if (cash == 0 && !closes) return;
        bool standing = _stands();
        w.usdc.mint(address(w.door), cash);
        try w.door.give(keys[key % 3], cash, closes) {
            if (standing && cash != 0) refillsWhileStanding++;
        } catch {}
    }

    /// @dev The curator queues a write-off, the timelock runs, and it lands with no sync.
    function writeOff(uint256 key) public observed {
        address c = keys[key % 3];
        vm.prank(w.curator);
        try IAceVaultDoor(address(w.vault)).submitWriteOff(c) {}
        catch {
            return;
        }
        vm.warp(vm.getBlockTimestamp() + w.vault.CAP_TIMELOCK());
        vm.roll(vm.getBlockNumber() + 1);
        try IAceVaultDoor(address(w.vault)).acceptWriteOff(c) {} catch {}
    }

    /// @dev The guardian exempts what stands now, at the hub's settled count read in the same block.
    function exempt() public observed {
        (, uint256 settled) = w.ace.lenderUnresolved(address(w.vault), address(w.usdc));
        bool unsyncedFall = _word(1) > w.vault.grossNav();
        vm.prank(w.guardian);
        try w.vault.exemptDeadPots(settled) {
            if (_hold() != 0) exemptionWroteHold++;
            if (unsyncedFall) exemptionsOverAnUnsyncedFall++;
        } catch {}
    }

    function deposit(uint256 amt) public observed {
        amt = _bound(amt, 1e6, 50_000e6);
        w.usdc.mint(LP, amt);
        vm.prank(LP);
        w.usdc.approve(address(w.vault), amt);
        bool standing = _stands();
        vm.prank(LP);
        try w.vault.deposit(amt, LP) {
            _entered(standing);
        } catch (bytes memory err) {
            _refused(standing, err);
        }
    }

    function mint(uint256 shares) public observed {
        shares = _bound(shares, 1e12, 5e16);
        w.usdc.mint(LP, w.vault.previewMint(shares) + 1e6);
        vm.prank(LP);
        w.usdc.approve(address(w.vault), type(uint256).max);
        bool standing = _stands();
        vm.prank(LP);
        try w.vault.mint(shares, LP) {
            _entered(standing);
        } catch (bytes memory err) {
            _refused(standing, err);
        }
    }

    function redeem(uint256 part) public observed {
        uint256 shares = w.vault.maxRedeem(LP) / _bound(part, 1, 4);
        if (shares == 0) return;
        vm.prank(LP);
        try w.vault.redeem(shares, LP, LP) {} catch {}
    }

    /// @dev Income no sync has seen, which can net a fall inside one sync.
    function donate(uint256 amt) public observed {
        w.usdc.mint(address(w.vault), _bound(amt, 1, 20_000e6));
    }

    function crank() public observed {
        w.vault.crank();
    }

    /// @dev WALKS EVERY RAIL ONCE before the campaign, deterministically: forge resets to the post-setUp state each run.
    /// @dev A collect stands the loss and entry refuses; cash refills it; a stranger's unsynced fall is exempted; an entry's own sync clears.
    /// @dev Last, unseen income nets a stranger's settle and the door collects it, so only the collect can stand that loss.
    function seed() external {
        borrow(0, 4_990e6); // the bound maps this to its largest ask, 5,000e6
        borrow(1, 4_990e6);
        borrow(1, 4_990e6);
        require(loans.length == 3, "SEED: all three loans opened");
        vm.warp(vm.getBlockTimestamp() + 8 days);
        vm.roll(vm.getBlockNumber() + 1);
        collect(0);
        require(_stands(), "SEED: the collect stood the loss");
        deposit(1_000e6);
        require(entryRefusedWhileStanding > 0, "SEED: an entry was refused while the loss stood");
        giveBack(0, 1_000e6, false);
        require(refillsWhileStanding > 0, "SEED: the door's cash refilled a standing loss");
        forceClose(1);
        exempt();
        require(exemptionsOverAnUnsyncedFall > 0, "SEED: an exemption landed over an unsynced fall");
        deposit(1_000e6);
        require(entriesOverAClearedCount > 0, "SEED: an entry's own sync cleared a standing count");
        donate(19_999e6); // the bound maps this to 20,000e6, four times the settle's fall
        forceClose(2);
        collect(2);
        require(nettedCollects > 0, "SEED: a collect stood a loss that unseen income had netted");
    }
}

/// @title AceVaultDoorRefillInvariant
/// @notice A door-mode vault stores no trough hold, and its exemption writes none.
/// @notice A standing count means no share has been sold since it was last zero, and a collect that books a pot stands the loss.
/// @notice The counts are zero whenever no loss stands, and the lens names a reason exactly when `maxDeposit` is shut.
contract AceVaultDoorRefillInvariantTest is AceVaultDoorRig {
    RefillHandler internal handler;

    function setUp() public override {
        super.setUp();
        MockStakeVault coll2 = new MockStakeVault(42);
        MockPersistenceRecord record2 = _record(address(coll2));
        RefillWiring memory wiring = RefillWiring(vault, terms, door, ace, usdc, lens, curator, guardian);
        handler = new RefillHandler(wiring, _doorMarket(address(coll), record), _doorMarket(address(coll2), record2));
        bytes4[] memory verbs = new bytes4[](14);
        verbs[0] = RefillHandler.borrow.selector;
        verbs[1] = RefillHandler.repay.selector;
        verbs[2] = RefillHandler.warp.selector;
        verbs[3] = RefillHandler.forceClose.selector;
        verbs[4] = RefillHandler.collect.selector;
        verbs[5] = RefillHandler.giveBack.selector;
        verbs[6] = RefillHandler.writeOff.selector;
        verbs[7] = RefillHandler.exempt.selector;
        verbs[8] = RefillHandler.deposit.selector;
        verbs[9] = RefillHandler.mint.selector;
        verbs[10] = RefillHandler.redeem.selector;
        verbs[11] = RefillHandler.donate.selector;
        verbs[12] = RefillHandler.crank.selector;
        verbs[13] = RefillHandler.giveBack.selector; // the door's return, weighted twice
        targetSelector(FuzzSelector({addr: address(handler), selectors: verbs}));
        targetContract(address(handler));
        handler.seed();
    }

    function _word(uint256 k) internal view returns (uint256) {
        bytes32[] memory s = new bytes32[](1);
        s[0] = bytes32(uint256(AceVaultFlows.ROOT) + k);
        return uint256(vault.extsload(s)[0]);
    }

    /// @notice (a) A door vault's trough hold reads zero, now and after every verb.
    function invariant_aDoorVaultNeverStoresATroughHold() public view {
        assertEq(uint48(_word(2) >> 200), 0, "a door vault stored a trough hold");
        assertEq(handler.holdWritten(), 0, "a verb left a trough hold on a door vault");
    }

    /// @notice (b) While a loss stands no deposit or mint has landed since the count was last zero, and an entry leaves no count behind.
    function invariant_aStandingCountMeansNoEntrySinceItWasLastZero() public view {
        assertEq(handler.entryWhileStanding(), 0, "a loss stood with an entry landed since the count was last zero");
        assertEq(handler.entryLeftACount(), 0, "an entry landed and left a count standing");
    }

    /// @notice (c) The guardian's exemption on a door vault leaves the trough hold zero, over an unsynced material fall too.
    function invariant_anExemptionOnADoorVaultLeavesNoHold() public view {
        assertEq(handler.exemptionWroteHold(), 0, "an exemption wrote a trough hold on a door vault");
    }

    /// @notice A collect that books a pot no exemption covers leaves the loss standing, so the goods' sale books at once even over a netted fall.
    function invariant_aCollectThatBooksAPotStandsTheLoss() public view {
        assertEq(handler.collectLeftNoLoss(), 0, "a collect booked a pot and left no loss standing");
    }

    /// @notice The deficit and the burnt count are zero whenever no loss stands.
    function invariant_theCountsAreZeroWheneverNoLossStands() public view {
        uint256 word = _word(11);
        if ((word >> 240) & 1 == 0) assertEq(uint240(word), 0, "a count stood with no loss standing");
        assertEq(handler.countWithoutFlag(), 0, "a verb left a count with no loss standing");
    }

    /// @notice The lens names no reason exactly when `maxDeposit` is open, now and after every verb.
    function invariant_theLensAndMaxDepositAgreeOnEntry() public view {
        (bytes4 reason,) = IRefillGateLens(address(lens)).entryGate(address(vault));
        assertEq(reason == bytes4(0), vault.maxDeposit(address(0xC0FFEE)) > 0, "the lens and maxDeposit disagree on entry");
        assertEq(handler.gateDisagrees(), 0, "a verb left the lens and maxDeposit disagreeing");
    }

    /// @notice Every rail the properties read was reached, so none holds over a loss that never stood or an entry that never landed.
    function afterInvariant() public view {
        assertGt(handler.standingSeen(), 0, "GHOST: no loss ever stood");
        assertGt(handler.entries(), 0, "GHOST: no entry landed");
        assertGt(handler.entriesOverAClearedCount(), 0, "GHOST: no entry's own sync cleared a standing count");
        assertGt(handler.entryRefusedWhileStanding(), 0, "GHOST: no entry was refused while a loss stood");
        assertGt(handler.exemptionsOverAnUnsyncedFall(), 0, "GHOST: no exemption landed over an unsynced fall");
        assertGt(handler.refillsWhileStanding(), 0, "GHOST: no return refilled a standing loss");
        assertGt(handler.nettedCollects(), 0, "GHOST: no collect booked a pot over a netted fall");
    }
}
