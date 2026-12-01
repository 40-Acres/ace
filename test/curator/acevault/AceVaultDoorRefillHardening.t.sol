// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {MockStakeVault} from "../../mocks/MockStakeVault.sol";
import {MockPersistenceRecord} from "../../mocks/MockPersistenceRecord.sol";
import {VaultSeed} from "../../utils/VaultSeed.sol";
import {AceVault} from "../../../src/vault/AceVault.sol";
import {AceVaultFlows, Terms, VaultConfig} from "../../../src/vault/libraries/AceVaultFlows.sol";
import {AceVaultNav} from "../../../src/vault/libraries/AceVaultNav.sol";
import {CapListing, ProductConfig} from "../../../src/vault/libraries/AceVaultCaps.sol";
import {IAceVaultDoor} from "../../../src/interfaces/IAceVaultDoor.sol";
import {AceVaultDoorRig} from "../vault/AceVaultDoorRig.sol";
import {MockTerms} from "../vault/MockTerms.sol";

/// @dev The lens view these rows hold against the vault's own `maxDeposit`.
interface IDoorGateLens {
    function entryGate(address vault) external view returns (bytes4 reason, uint256 until);
}

/// @notice An AceVault with `AceVaultNav.stampVest` and `burnVest` exposed UNCHANGED, so a burn's return reads against the vest it retired.
/// @dev It substitutes no arithmetic and mocks nothing; without it a burn's instant is whatever a hub event falls on.
contract BurnVestHarness is AceVault {
    constructor(VaultConfig memory cfg, ProductConfig memory pc, CapListing[] memory caps) AceVault(cfg, pc, caps, "Burn", "hBRN") {}

    function stamp(uint256 amount) external {
        AceVaultNav.stampVest(amount, VEST_WINDOW);
    }

    function burn(uint256 amount) external returns (uint256) {
        return AceVaultNav.burnVest(amount, VEST_WINDOW);
    }

    function maturity() external view returns (uint64) {
        return AceVaultFlows.vaultLayout().vestMaturity;
    }
}

/// @title AceVaultDoorRefillHardening
/// @notice What re-vests at a door's return is the cash past the deficit capped at the burnt gain, in any order and split of returns.
/// @notice A refill never recognizes value faster than a vault that saw no loss, and the fee charges only NAV past the per-share high-water.
/// @notice No return reverts, and the lens and `maxDeposit` agree on entry at every door state.
/// @dev Pure additions beside `AceVaultDoorRefill.t.sol`; every figure is measured off the vault's own views, never re-derived from its arithmetic.
contract AceVaultDoorRefillHardeningTest is AceVaultDoorRig {
    uint256 internal constant P = 40_000e6; // a loan of 4% of NAV
    uint256 internal constant BIG = 80_000e18; // twice the principal's units at the record's 2 USDC
    uint256 internal constant GAIN = 10_000e6; // a donation of 1% of NAV, under the gain gate
    uint256 internal constant REFILL = 11; // the refill's word, at its offset from `ace.curatorvault`
    uint256 internal constant CAROL_CASH = 400_000e6; // a second LP, whose exits run during an open key
    uint16 internal constant FEE = 2_000; // a 20% performance fee for the fee rows
    address internal constant UNKNOWN = address(0x1234); // a key no market names and no collect opens

    address internal carol = address(0xCA201);
    MockStakeVault internal coll2;
    MockPersistenceRecord internal record2;

    uint256 internal _entropy; // the row's fuzz seed, stretched by `_pick`
    uint256 internal _draws; // how many picks the row has drawn

    /// @dev Every figure a row compares across a verb.
    struct Reads {
        uint256 nav;
        uint256 unvested;
        uint256 deficit;
        uint256 burnt;
        bool stands;
    }

    function setUp() public override {
        super.setUp();
        coll2 = new MockStakeVault(42);
        record2 = _record(address(coll2));
        _lp(carol, CAROL_CASH);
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

    function _reads() internal view returns (Reads memory r) {
        (r.deficit, r.burnt, r.stands) = _refill();
        (r.nav, r.unvested) = (vault.totalAssets(), vault.unvested());
    }

    function _assertCleared(string memory why) internal view {
        (uint256 deficit, uint256 burnt, bool stands) = _refill();
        assertEq(deficit, 0, why);
        assertEq(burnt, 0, why);
        assertFalse(stands, why);
    }

    /// @dev The lens names no reason exactly when `maxDeposit` is open.
    function _assertGateAgrees(string memory at) internal view {
        (bytes4 reason,) = IDoorGateLens(address(lens)).entryGate(address(vault));
        assertEq(reason == bytes4(0), vault.maxDeposit(bob) > 0, at);
    }

    /// @dev A draw in `[lo, hi]` off the row's seed.
    function _pick(uint256 lo, uint256 hi) internal returns (uint256) {
        uint256 x = uint256(keccak256(abi.encode(_entropy, ++_draws)));
        return hi <= lo ? lo : lo + (x % (hi - lo + 1));
    }

    // ---- loans and falls ----

    /// @dev A loan of `p` on `c` against twice its units.
    function _openOn(address c, MockPersistenceRecord r, uint256 p) internal returns (uint256) {
        terms.setTerms(_doorMarket(c, r), Terms({units: p * 2e12, principal: p, tenor: 0, minBufferWad: 0}));
        return _borrowAs(borrower, c, p * 2e12, p);
    }

    /// @dev `n` loans of drawn sizes alternating the two keys, their fees seen by a crank, then the clock past their shared expiry.
    function _openLoans(uint256 n) internal returns (uint256[] memory ids) {
        ids = new uint256[](n);
        for (uint256 i; i < n; ++i) {
            uint256 p = _pick(1_000e6, 12_000e6);
            ids[i] = i % 2 == 0 ? _openOn(address(coll), record, p) : _openOn(address(coll2), record2, p);
        }
        vault.crank();
        _warpTo(read.loan(ids[n - 1]).expiry + 1);
        vault.crank();
    }

    /// @dev The loan `P` against `BIG`, its fee seen by a crank so it has vested by the expiry, then the clock past it.
    function _lapse() internal returns (uint256 loanId) {
        terms.setTerms(_doorMarket(address(coll), record), Terms({units: BIG, principal: P, tenor: 0, minBufferWad: 0}));
        loanId = _borrowAs(borrower, address(coll), BIG, P);
        vault.crank();
        _warpTo(read.loan(loanId).expiry + 1);
    }

    /// @dev Settle `id`, by the door's collect or by a stranger's `forceClose` and a crank; the count grows by the NAV it took and the gain it burnt.
    function _fall(uint256 id, bool byDoor) internal {
        vault.crank();
        Reads memory a = _reads();
        if (byDoor) {
            _collect(id);
        } else {
            vm.prank(stranger);
            ace.forceClose(id);
            vault.crank();
        }
        Reads memory b = _reads();
        assertTrue(b.stands, "a fall over unsold goods did not stand the loss");
        assertEq(b.deficit, a.deficit + Math.saturatingSub(a.nav, b.nav), "the deficit did not grow by the NAV the fall took");
        assertEq(b.burnt + b.unvested, a.burnt + a.unvested, "the burnt count did not grow by the deferred gain the fall retired");
    }

    /// @dev Carol redeems a drawn part of what she may; the exit takes its cash from NAV and leaves the count alone.
    function _exitCarol() internal returns (uint256 paid) {
        uint256 shares = vault.maxRedeem(carol) / _pick(2, 4);
        if (shares == 0) return 0;
        Reads memory a = _reads();
        vm.prank(carol);
        paid = vault.redeem(shares, carol, carol);
        Reads memory b = _reads();
        assertEq(b.nav, a.nav - paid, "an exit during an open key took other than its cash from NAV");
        assertEq(b.deficit, a.deficit, "an exit moved the deficit");
        assertEq(b.burnt, a.burnt, "an exit moved the burnt count");
    }

    /// @dev Put every pot the hub still holds at the door; that moves neither NAV nor the count.
    function _collectAll(uint256[] memory ids) internal {
        Reads memory a = _reads();
        for (uint256 i; i < ids.length; ++i) {
            _collect(ids[i]);
        }
        Reads memory b = _reads();
        assertEq(b.nav, a.nav, "collecting settled pots moved NAV");
        assertEq(b.deficit, a.deficit, "collecting settled pots moved the deficit");
        assertEq(b.burnt, a.burnt, "collecting settled pots moved the burnt count");
    }

    /// @dev Return `total` in `m` drawn chunks under drawn keys, none closing; each chunk's cash is booked or re-vested, all of it.
    function _returnInChunks(uint256 total, uint256 m) internal returns (uint256 booked, uint256 revested) {
        address[3] memory keys = [address(coll), address(coll2), address(usdc)];
        uint256 left = total;
        for (uint256 j; j < m; ++j) {
            uint256 c = j == m - 1 ? left : _pick(0, left);
            left -= c;
            if (c == 0) continue;
            vault.crank();
            Reads memory a = _reads();
            _give(keys[_pick(0, 2)], c, false);
            Reads memory b = _reads();
            assertGe(b.nav, a.nav, "a return lowered NAV");
            assertGe(b.unvested, a.unvested, "a return lowered the deferred gain");
            assertEq(b.nav + b.unvested, a.nav + a.unvested + c, "a return's cash was neither booked nor re-vested");
            (booked, revested) = (booked + (b.nav - a.nav), revested + (b.unvested - a.unvested));
            _warpBy(_pick(0, VEST_W / 4));
        }
    }

    // ---- 1. the refill's bound ----

    /// @notice Over falls on several keys (burn, decay, exits, either settle path), what re-vests is the cash past the deficit capped at the burnt gain.
    /// @notice It holds for any split of the returns under any key, so what books at once is at most the deficit plus the cash past both counts.
    function testFuzz_Refill_WhatRevestsIsTheCashPastTheDeficitCappedAtTheBurntGainInAnyOrder(uint256 seed) public {
        _entropy = seed;
        uint256[] memory ids = _openLoans(_pick(2, 4));
        uint256 gain = _pick(0, 3) == 0 ? 0 : _pick(1, 20_000e6);
        if (gain != 0) {
            usdc.mint(address(vault), gain);
            vault.crank();
            _warpBy(_pick(0, VEST_W / 2));
        }
        uint256 start = _pick(0, ids.length - 1);
        for (uint256 j; j < ids.length; ++j) {
            if (_pick(0, 2) == 0) _exitCarol();
            _fall(ids[(start + j) % ids.length], _pick(0, 1) == 0);
            _warpBy(_pick(0, VEST_W / 4));
        }
        _collectAll(ids);
        (uint256 d0, uint256 b0, bool stands) = _refill();
        assertTrue(stands, "premise: the loss stands over the open keys");
        uint256 regime = _pick(0, 2); // under the deficit, inside the burnt slice, or past both
        uint256 total = regime == 0 ? _pick(0, d0) : regime == 1 ? _pick(d0, d0 + b0) : _pick(d0 + b0, 2 * (d0 + b0) + 50_000e6);
        (uint256 booked, uint256 revested) = _returnInChunks(total, _pick(1, 4));
        emit log_named_uint("counted deficit", d0);
        emit log_named_uint("counted burnt gain", b0);
        emit log_named_uint("cash returned", total);
        assertEq(revested, Math.min(Math.saturatingSub(total, d0), b0), "what re-vested is not the cash past the deficit capped at the burnt gain");
        assertEq(booked, total - revested, "what booked at once is not the rest of the cash");
        assertLe(booked, d0 + Math.saturatingSub(total, d0 + b0), "what booked at once passed the deficit plus the cash past both counts");
        (uint256 d1, uint256 b1, bool still) = _refill();
        assertEq(d1, Math.saturatingSub(d0, total), "the deficit left is not the deficit less the cash");
        assertEq(b1, b0 - revested, "the burnt count left is not the burnt count less what re-vested");
        assertTrue(still, "a return with every key open cleared the count");
    }

    /// @notice With nothing vesting at the defaults, a return of exactly the counted falls, in any split, leaves NAV at the no-loss NAV to an atom.
    /// @notice The no-loss NAV is the NAV before the defaults less only what the exits during the open keys took.
    function testFuzz_Refill_ReturningExactlyTheCountedFallsRestoresTheNoLossNav(uint256 seed) public {
        _entropy = seed;
        uint256[] memory ids = _openLoans(_pick(2, 4));
        assertEq(vault.unvested(), 0, "premise: nothing vests at the defaults");
        uint256 navPre = vault.totalAssets();
        uint256 exited;
        uint256 start = _pick(0, ids.length - 1);
        for (uint256 j; j < ids.length; ++j) {
            if (_pick(0, 2) == 0) exited += _exitCarol();
            _fall(ids[(start + j) % ids.length], _pick(0, 1) == 0);
            _warpBy(_pick(0, VEST_W));
        }
        _collectAll(ids);
        (uint256 d0, uint256 b0,) = _refill();
        assertEq(b0, 0, "premise: no gain was vesting, so none burnt");
        assertGt(d0, 0, "premise: the defaults took NAV");
        _returnInChunks(d0, _pick(1, 4));
        assertApproxEqAbs(vault.totalAssets(), navPre - exited, 1, "NAV after the counted falls came back is not the no-loss NAV");
        assertEq(vault.unvested(), 0, "a return of the counted falls vests");
        (uint256 d1,,) = _refill();
        assertEq(d1, 0, "the deficit outlived a return of all of it");
    }

    /// @notice A return of exactly the deficit re-vests nothing; only cash past it re-covers the burnt gain.
    /// @dev MUTATION TARGET: in `AceVaultNav.refill`, take the burnt slice before the deficit and this fails on the first return.
    function test_Refill_AReturnOfTheDeficitAloneRevestsNothing() public {
        uint256 loanId = _lapse();
        usdc.mint(address(vault), GAIN);
        vault.crank();
        _warpBy(VEST_W / 2);
        _collect(loanId);
        (uint256 deficit, uint256 burnt,) = _refill();
        assertGt(deficit, 0, "premise: the fall passed the deferred gain");
        assertGt(burnt, 0, "premise: the fall burnt a pending gain");
        Reads memory a = _reads();
        _give(address(coll), deficit, false);
        Reads memory b = _reads();
        assertEq(b.unvested, a.unvested, "a return of the deficit alone re-vested");
        assertEq(b.nav, a.nav + deficit, "a return of the deficit alone did not book at once");
        _give(address(coll), burnt, false);
        Reads memory c = _reads();
        assertEq(c.unvested, b.unvested + burnt, "the cash past the deficit did not re-vest the burnt gain");
        assertEq(c.nav, b.nav, "the cash re-covering the burnt gain booked at once");
        (uint256 d1, uint256 b1, bool stands) = _refill();
        assertEq(d1 + b1, 0, "the counts outlived a return of both");
        assertTrue(stands, "the count cleared with the key open");
    }

    // ---- 2. never a faster vest ----

    /// @notice After any refill, NAV is never past a vault that saw neither the fall nor the return, beyond the cash above the net fall and an atom.
    /// @notice Once the cash covers the net fall, the vest left is never under that vault's by more than an atom.
    /// @dev The fall may be netted inside one sync by unseen income, so the comparison is against the net fall a sync saw.
    function testFuzz_Refill_NeverVestsFasterThanANoLossVault(uint256 principal, uint256 gain, uint256 elapsed, uint256 netted, uint256 delay, uint256 cash)
        public
    {
        uint256 loanId = _vestOverALapsedLoan(bound(principal, 10e6, 40_000e6), bound(gain, 1, 40_000e6), bound(elapsed, 0, VEST_W - 1));
        uint256 tRefill = _now() + bound(delay, 0, VEST_W);
        (uint256 navB, uint256 unvestedB) = _noLossAt(tRefill);
        uint256 f = _nettedFall(loanId, netted);
        _warpTo(tRefill);
        cash = bound(cash, 0, f + 20_000e6);
        if (cash != 0) _give(address(coll), cash, false);
        assertLe(vault.totalAssets(), navB + Math.saturatingSub(cash, f) + 1, "the refill booked faster than a no-loss vault, past the cash above the fall");
        if (cash >= f) assertGe(vault.unvested() + 1, unvestedB, "the refill left less vesting than a no-loss vault, by more than an atom");
    }

    /// @dev A loan of `principal` past its expiry, then a donation of `gain` seen by a crank and `elapsed` of its window run.
    function _vestOverALapsedLoan(uint256 principal, uint256 gain, uint256 elapsed) internal returns (uint256 loanId) {
        loanId = _openOn(address(coll), record, principal);
        vault.crank();
        _warpTo(read.loan(loanId).expiry + 1);
        usdc.mint(address(vault), gain);
        vault.crank();
        _warpBy(elapsed);
    }

    /// @dev NAV and the deferred gain at `t` of the vault as it stands, with nothing more happening: the no-loss vault.
    function _noLossAt(uint256 t) internal returns (uint256 nav, uint256 deferred) {
        uint256 tSnap = _now();
        uint256 snap = vm.snapshotState();
        _warpTo(t);
        (nav, deferred) = (vault.totalAssets(), vault.unvested());
        vm.revertToState(snap);
        assertEq(vm.getBlockTimestamp(), tSnap, "premise: the revert restored the clock");
    }

    /// @dev A stranger settles `loanId` with drawn unseen income landing first, and a crank sees the net fall; it returns that fall.
    function _nettedFall(uint256 loanId, uint256 netted) internal returns (uint256 f) {
        uint256 g0 = vault.grossNav();
        uint256 snap = vm.snapshotState();
        vm.prank(stranger);
        ace.forceClose(loanId);
        uint256 settleFall = g0 - vault.grossNav();
        vm.revertToState(snap);
        usdc.mint(address(vault), bound(netted, 0, settleFall - 1));
        vm.prank(stranger);
        ace.forceClose(loanId);
        vault.crank();
        f = g0 - vault.grossNav();
        assertGt(f, 0, "premise: the crank saw a fall");
        (,, bool stands) = _refill();
        assertTrue(stands, "premise: the fall over the hub's unsold pot stands");
    }

    /// @notice The floor/ceil case pinned: a vest of basis 19 read at nine tenths of its window burns two atoms for a fall of one.
    /// @notice The deficit counts nothing, NAV reads an atom up, and a return of the fall re-vests one atom: an atom under the no-loss vest.
    function test_Refill_ABurnPastTheFallByAnAtomCountsNoDeficitAndRevestsNoFaster() public {
        uint256 loanId = _lapse();
        vault.crank();
        assertEq(vault.unvested(), 0, "premise: the loan's fee has vested");
        usdc.mint(address(vault), 19);
        vault.crank();
        _warpBy(VEST_W / 10);
        Reads memory a = _reads();
        assertEq(a.unvested, 18, "premise: basis 19 reads 18 at nine tenths of the window");
        uint256 f = _nettedFall(loanId, type(uint256).max);
        assertEq(f, 1, "premise: the net fall is one atom");
        Reads memory b = _reads();
        assertEq(b.unvested, 16, "the burn of a one-atom fall did not retire two atoms");
        assertEq(b.deficit, 0, "a fall the burn covered counted a deficit");
        assertEq(b.burnt, 2, "the burnt count is not the gain the burn retired");
        assertEq(b.nav, a.nav + 1, "the floor/ceil burn did not lift NAV by its one atom");
        _give(address(coll), 1, false);
        Reads memory c = _reads();
        assertEq(c.unvested, 17, "a return of the fall did not re-vest it");
        assertGe(c.unvested + 1, a.unvested, "the refill left more than an atom less vesting than the no-loss vault");
        assertLe(c.nav, a.nav + 1, "the refill booked more than an atom faster than the no-loss vault");
        _give(address(coll), 1, false);
        Reads memory d = _reads();
        assertEq(d.unvested, a.unvested, "the second atom did not re-vest the rest of the burnt gain");
        assertEq(d.burnt, 0, "the burnt count outlived a return of all of it");
    }

    /// @notice `burnVest` retires at least the fall, or the whole vest, and passes the fall by at most an atom, and it returns what it retired.
    /// @notice So the pass-through `fall - burnt` is exactly the fall past the vest and never overstates the loss.
    function testFuzz_BurnVest_TheBurnCoversTheFallAndPassesItByAtMostAnAtom(uint256 first, uint256 second, uint256 gap, uint256 at, uint256 fall) public {
        BurnVestHarness h = _harness();
        h.stamp(bound(first, 1, 1e30));
        _warpBy(bound(gap, 0, VEST_W - 1));
        h.stamp(bound(second, 0, 1e30));
        uint64 maturity = h.maturity();
        _warpBy(bound(at, 0, maturity - _now() - 1));
        uint256 deferred = h.unvested();
        assertGt(deferred, 0, "premise: a gain still vests");
        fall = bound(fall, 1, 2 * deferred + 2);
        uint256 burnt = h.burn(fall);
        uint256 left = h.unvested();
        assertEq(burnt, deferred - left, "the burn returned other than the gain it retired");
        if (fall < deferred) {
            assertGe(burnt, fall, "the burn retired less than the fall");
            assertLe(burnt, fall + 1, "the burn passed the fall by more than an atom");
        } else {
            assertEq(left, 0, "a fall past the vest left some of it vesting");
        }
        assertEq(Math.saturatingSub(fall, burnt), Math.saturatingSub(fall, deferred), "the pass-through is not the fall past the vest");
        assertEq(h.maturity(), maturity, "the burn moved the vest's clock");
    }

    /// @notice The pinned floor/ceil case on the bare library: basis 19 at nine tenths of the window, a fall of one, a burn of two.
    function test_BurnVest_Basis19AtNineTenthsBurnsTwoForAFallOfOne() public {
        BurnVestHarness h = _harness();
        h.stamp(19);
        _warpBy(VEST_W / 10);
        assertEq(h.unvested(), 18, "premise: basis 19 reads 18 at nine tenths of the window");
        assertEq(h.burn(1), 2, "the burn of one atom did not retire two");
        assertEq(h.unvested(), 16, "the vest left is not the vest less the burn");
    }

    /// @dev A non-door harness vault on the rig's hub, its terms first at its address-to-be.
    function _harness() internal returns (BurnVestHarness h) {
        VaultConfig memory cfg = _cfg();
        address predicted = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        MockTerms t = new MockTerms(predicted, address(ace));
        ProductConfig memory pc = _pc();
        pc.terms = address(t);
        VaultSeed.fund(cfg, predicted);
        h = new BurnVestHarness(cfg, pc, _listing(predicted, _caps(UNCAPPED, 0, UNCAPPED)));
        assertEq(address(h), predicted, "rig: the harness landed off its predicted address");
    }

    // ---- 4. the fee across a refill ----

    /// @dev Swap the rig's vault for a door vault charging `bps`, with alice and carol as LPs.
    function _feeVault(uint16 bps) internal {
        VaultConfig memory cfg = _cfg();
        cfg.perfFeeBps = bps;
        (vault, terms, door) = _deployDoor(cfg, _pc(), _caps(ROW, UNCAPPED, UNCAPPED));
        dv = IAceVaultDoor(address(vault));
        _setDoorTerms(address(coll), record);
        _lp(alice, LP_CASH);
        _lp(carol, CAROL_CASH);
    }

    /// @dev What `shares` of the curator's are worth now.
    function _worth(uint256 shares) internal view returns (uint256) {
        return vault.previewRedeem(shares);
    }

    /// @notice The climb back to the high-water charges no fee; the income past it is charged `FEE` of itself, in the call that books it.
    function test_RefillFee_TheClimbBackChargesNothingAndIncomePastTheHighWaterIsCharged() public {
        _feeVault(FEE);
        uint256 loanId = _lapse();
        vault.crank();
        uint256 nav0 = vault.totalAssets();
        assertEq(vault.feeHighWater(), nav0, "premise: the fee is collected up to NAV before the default");
        _collect(loanId);
        (uint256 booked,,) = _seized(address(coll));
        (uint256 deficit,,) = _refill();
        uint256 cur0 = vault.balanceOf(curator);
        _give(address(coll), deficit, false);
        assertEq(vault.totalAssets(), nav0, "the climb back did not return NAV to the high-water");
        assertEq(vault.balanceOf(curator), cur0, "the climb back to the high-water charged a fee");
        uint256 rest = booked - deficit + 5_000e6;
        _give(address(coll), rest, true);
        uint256 fee = _worth(vault.balanceOf(curator) - cur0);
        emit log_named_uint("fee charged at the refill", fee);
        assertApproxEqAbs(fee, rest * FEE / 10_000, 3, "the refill's fee is not its share of NAV past the high-water");
    }

    /// @notice Exits during an open key carry the high-water per share, and the climb back to it charges nothing.
    /// @notice The fee at the refill is `FEE` of NAV past it, which includes the exiters' forfeited recovery.
    function test_RefillFee_ExitsDuringAnOpenKeyCarryTheHighWaterPerShareAndTheRefillChargesOnlyPastIt() public {
        _feeVault(FEE);
        uint256 loanId = _lapse();
        vault.crank();
        (uint256 hw0, uint256 vs0) = (vault.feeHighWater(), vault.totalSupply() + AceVaultFlows.VIRTUAL_SHARES);
        _collect(loanId);
        (uint256 booked,,) = _seized(address(coll));
        (uint256 deficit,,) = _refill();
        uint256 half = vault.balanceOf(carol) / 2;
        vm.prank(carol);
        vault.redeem(half, carol, carol);
        (uint256 hw1, uint256 nav1) = (vault.feeHighWater(), vault.totalAssets());
        uint256 vs1 = vault.totalSupply() + AceVaultFlows.VIRTUAL_SHARES;
        assertApproxEqAbs(hw1, Math.mulDiv(hw0, vs1, vs0), 1, "the high-water is not carried per share across an exit at the trough");
        uint256 climb = hw1 - nav1;
        assertLt(climb, deficit, "premise: the exit leaves the climb to the per-share high-water under the counted fall");
        uint256 cur0 = vault.balanceOf(curator);
        _give(address(coll), climb, false);
        assertEq(vault.totalAssets(), hw1, "the climb did not return NAV to the per-share high-water");
        assertEq(vault.balanceOf(curator), cur0, "the climb back to the per-share high-water charged a fee");
        uint256 rest = booked - climb + 5_000e6;
        _give(address(coll), rest, true);
        uint256 fee = _worth(vault.balanceOf(curator) - cur0);
        emit log_named_uint("fee charged at the refill", fee);
        emit log_named_uint("of which on the exiters' forfeited recovery", (deficit - climb) * FEE / 10_000);
        assertApproxEqAbs(fee, rest * FEE / 10_000, 3, "the refill's fee is not its share of NAV past the per-share high-water");
    }

    /// @notice CHARACTERIZATION (P-7, accepted): fee shares minted while goods are unsold price at the trough and share the refill pro rata.
    /// @notice The fee charged in all is the no-loss vault's; the curator's only excess is those early shares' share of the refill, logged.
    function test_RefillFee_CharacterizeTroughPricedFeeSharesShareTheRefill() public {
        _feeVault(FEE);
        uint256 loanId = _lapse();
        vault.crank();
        uint256 cur0 = vault.balanceOf(curator);
        _collect(loanId);
        (uint256 booked,,) = _seized(address(coll));
        (uint256 deficit,,) = _refill();
        uint256 g = 2 * deficit;
        usdc.mint(address(vault), g);
        vault.crank();
        _warpBy(VEST_W);
        vault.crank();
        uint256 early = vault.balanceOf(curator) - cur0;
        assertGt(early, 0, "premise: a fee was charged while the goods were unsold");
        assertEq(lens.openSeized(address(vault)), 1, "premise: the key is still open at that fee");
        (uint256 worthBefore, uint256 supplyBefore) = (_worth(early), vault.totalSupply());
        _give(address(coll), booked, true);
        uint256 gain = _worth(early) - worthBefore;
        emit log_named_uint("trough-priced fee shares' share of the refill", gain);
        assertGt(gain, 0, "the trough-priced fee shares did not share the refill");
        assertLe(gain, Math.mulDiv(booked, early, supplyBefore + AceVaultFlows.VIRTUAL_SHARES) + 1, "the early fee shares took past their pro-rata share");
        uint256 noLossFee = (g + booked - deficit) * FEE / 10_000;
        uint256 feeWorth = _worth(vault.balanceOf(curator) - cur0);
        emit log_named_uint("fee a no-loss vault would charge", noLossFee);
        emit log_named_uint("curator's fee worth after the refill", feeWorth);
        assertApproxEqAbs(feeWorth, noLossFee + gain, 6, "the curator's fee worth is not the no-loss fee plus the early shares' share");
    }

    // ---- the collect stands the loss ----

    /// @notice However much unseen income nets a stranger's settle before the door's collect, the collect stands the loss and its sale books at once.
    /// @dev MUTATION TARGET: delete `$.lossStands = true;` in `AceVaultFlows._book` and every run whose income covers the fall fails.
    function testFuzz_Refill_ACollectStandsTheLossHoweverMuchIncomeNetsTheFall(uint256 income) public {
        uint256 loanId = _lapse();
        usdc.mint(address(vault), bound(income, 0, 3 * P));
        vm.prank(stranger);
        ace.forceClose(loanId);
        _collect(loanId);
        Reads memory a = _reads();
        assertTrue(a.stands, "the collect did not stand the loss");
        assertEq(a.burnt, 0, "premise: nothing vested at the settle, so nothing burnt");
        (uint256 booked,,) = _seized(address(coll));
        _give(address(coll), booked, true);
        Reads memory b = _reads();
        assertEq(b.nav, a.nav + booked, "the sale of a netted default did not book at once");
        assertEq(b.unvested, a.unvested, "the sale of a netted default vests");
        _assertCleared("the closing return left the count standing");
    }

    // ---- 5. no return reverts ----

    /// @notice A cashless close of one key while another stands, and of keys the door never held, never reverts and leaves the count standing.
    function test_Refill_ACashlessCloseOfOneKeyWhileAnotherStandsKeepsTheCount() public {
        uint256 a = _openOn(address(coll), record, 20_000e6);
        uint256 b = _openOn(address(coll2), record2, 10_000e6);
        vault.crank();
        _warpTo(read.loan(a).expiry + 1);
        _collect(a);
        _collect(b);
        Reads memory r0 = _reads();
        assertTrue(r0.stands, "premise: the loss stands");
        assertEq(r0.burnt, 0, "premise: no gain was vesting at the defaults");
        _give(address(coll), 0, true);
        _give(UNKNOWN, 0, true);
        _give(address(usdc), 0, true);
        Reads memory r1 = _reads();
        assertTrue(r1.stands, "a cashless close with another key open cleared the count");
        assertEq(r1.deficit, r0.deficit, "a cashless close moved the deficit");
        assertEq(r1.nav, r0.nav, "a cashless close moved NAV");
        assertEq(lens.openSeized(address(vault)), 1, "a close of a key never held closed another");
        assertEq(vault.maxDeposit(bob), 0, "entry opened over an open key");
        _assertGateAgrees("the lens and maxDeposit disagree over one open key");
        _give(address(coll2), r1.deficit, true);
        assertEq(vault.totalAssets(), r1.nav + r1.deficit, "the last key's closing return did not book at once");
        _assertCleared("the last key's closing return left the count standing");
        _assertGateAgrees("the lens and maxDeposit disagree once every key is closed");
    }

    /// @notice Cash far past the deficit and the burnt gain never reverts: all of it books at once but the burnt gain, which re-vests exactly.
    function testFuzz_Refill_CashFarPastTheCountNeverRevertsAndBooksAllButTheBurntGain(uint256 cash) public {
        uint256 loanId = _lapse();
        usdc.mint(address(vault), GAIN);
        vault.crank();
        _warpBy(VEST_W / 2);
        _collect(loanId);
        Reads memory a = _reads();
        assertGt(a.burnt, 0, "premise: the fall burnt a pending gain");
        cash = bound(cash, a.deficit + a.burnt, 2 ** 200);
        _give(address(coll), cash, true);
        Reads memory b = _reads();
        assertEq(b.nav, a.nav + cash - a.burnt, "the return did not book all but the burnt gain at once");
        assertEq(b.unvested, a.unvested + a.burnt, "the burnt gain did not re-vest exactly");
        _assertCleared("the closing return left the count standing");
        _assertGateAgrees("the lens and maxDeposit disagree after a return far past the count");
    }

    /// @notice A return under the asset's key, as `forwardCash` makes, while a loss stands: it books at once into the pooled deficit and touches no key.
    function test_Refill_AReturnUnderTheAssetKeyWhileALossStandsBooksAtOnceAndTouchesNoKey() public {
        _collect(_lapse());
        (uint256 booked,,) = _seized(address(coll));
        Reads memory a = _reads();
        uint256 half = a.deficit / 2;
        _give(address(usdc), half, false);
        Reads memory b = _reads();
        assertEq(b.nav, a.nav + half, "a return under the asset's key did not book at once");
        assertEq(b.deficit, a.deficit - half, "a return under the asset's key did not refill the pooled deficit");
        assertTrue(b.stands, "a return under the asset's key cleared the count");
        (uint256 v, bool open,) = _seized(address(usdc));
        assertEq(v, 0, "the asset's key took a value");
        assertFalse(open, "the asset's key opened");
        (uint256 vc, bool oc,) = _seized(address(coll));
        assertEq(vc, booked, "a return under the asset's key moved the goods' key");
        assertTrue(oc, "a return under the asset's key closed the goods' key");
        _give(address(usdc), 0, true);
        Reads memory c = _reads();
        assertTrue(c.stands, "a cashless close of the asset's key cleared the count");
        assertEq(lens.openSeized(address(vault)), 1, "a cashless close of the asset's key closed the goods' key");
        assertEq(vault.maxDeposit(bob), 0, "entry opened over the open goods' key");
    }

    // ---- 3c. the exemption, for the mutant the existing rows miss ----

    /// @notice An exemption over a stranger's unsynced material fall stores no hold on a door vault, so a gain vesting later never shuts entry.
    /// @dev MUTATION TARGET: drop `DOOR == address(0)` from `exemptDeadPots`'s hub-ask test and the mark lands here, read by `troughHeld` for good.
    function test_Refill_AnExemptionOverAnUnsyncedFallStoresNoHoldSoAVestingGainNeverShutsEntry() public {
        uint256 loanId = _lapse();
        vm.prank(stranger);
        ace.forceClose(loanId);
        assertGt(_word(1), vault.grossNav(), "premise: the fall is unsynced at the exemption");
        (, uint256 settled) = ace.lenderUnresolved(address(vault), address(usdc));
        vm.prank(guardian);
        vault.exemptDeadPots(settled);
        assertEq(_hold(), 0, "an exemption over an unsynced fall stored a hold on a door vault");
        vault.crank();
        _assertCleared("the sync over the exemption left the count standing");
        usdc.mint(address(vault), GAIN);
        vault.crank();
        assertGt(vault.unvested(), 0, "premise: a material gain vests");
        assertGt(vault.maxDeposit(bob), 0, "a vesting gain under the gate shut entry over a door vault's stray hold");
        _assertGateAgrees("the lens and maxDeposit disagree after the exemption");
        _lp(bob, 1_000e6);
    }

    // ---- 6. the lens agrees with maxDeposit ----

    /// @notice Across every door state the refill rows reach, the lens names no reason exactly when `maxDeposit` is open.
    function test_Gate_TheLensAndMaxDepositAgreeAtEveryDoorState() public {
        _assertGateAgrees("at genesis");
        uint256 loanId = _lapse();
        _assertGateAgrees("past a live loan's expiry");
        vm.prank(stranger);
        ace.forceClose(loanId);
        _assertGateAgrees("over a stranger's unsynced settle");
        vault.crank();
        _assertGateAgrees("over the hub's unsold pot");
        _collect(loanId);
        _assertGateAgrees("over an open key");
        usdc.mint(address(vault), 100_000e6);
        vault.crank();
        _assertGateAgrees("over an open key with a gain past the gate vesting");
        (uint256 booked,,) = _seized(address(coll));
        _give(address(coll), booked / 2, false);
        _assertGateAgrees("after a return that leaves the key open");
        _give(address(coll), booked - booked / 2, true);
        _assertGateAgrees("after the closing return, the gain still vesting");
        _warpBy(VEST_W);
        _assertGateAgrees("once the gain has vested");
        _setDoorTerms(address(coll), record);
        uint256 second = _defaulted();
        _collect(second);
        vm.prank(curator);
        dv.submitWriteOff(address(coll));
        _warpBy(CAP_LOCK);
        dv.acceptWriteOff(address(coll));
        (,, bool stands) = _refill();
        assertTrue(stands, "premise: the write-off landed with no sync");
        _assertGateAgrees("after a write-off with no sync since");
        _give(address(coll), 100e6, false);
        _assertGateAgrees("after a return over the written-off key");
        uint256 third = _defaulted();
        _collect(third);
        (, uint256 settled) = ace.lenderUnresolved(address(vault), address(usdc));
        vm.prank(guardian);
        vault.exemptDeadPots(settled);
        _assertGateAgrees("after an exemption with no sync since");
        vault.crank();
        _assertGateAgrees("after the sync over the exemption");
        vm.prank(curator);
        vault.setDrain(true);
        _assertGateAgrees("while draining");
        vm.prank(curator);
        vault.setDrain(false);
        _assertGateAgrees("after the drain lifts");
    }
}
