// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import {AceVault, VaultConfig} from "../../../src/vault/AceVault.sol";
import {IAceVaultDoor} from "../../../src/interfaces/IAceVaultDoor.sol";
import {Listing} from "../../../src/vault/curated/CuratorTerms.sol";
import {CuratedVaults} from "../../utils/CuratedVaults.sol";
import {VaultSeed} from "../../utils/VaultSeed.sol";
import {AceVaultRig} from "./AceVaultRig.sol";

/// @title AceVaultSetPerfFee
/// @notice The curator moves the performance fee at once: growth already in NAV pays the old rate, and the next growth the new one.
/// @notice A change never moves the high-water, and the rate moves within one bps to the ceiling, so a vault's zero is fixed for life.
contract AceVaultSetPerfFeeTest is AceVaultRig {
    uint256 internal constant P = 150_000e6;
    uint256 internal constant BIG_UNITS = 300_000e18;
    uint256 internal constant GAIN = 50_000e6;
    uint256 internal constant SEED_GAIN = 1_000e6; // a donation to a vault holding only its seed

    event PerfFeeSet(uint16 bps);
    event ValueDeferred(uint256 amount);

    function _feeVault(uint16 bps) internal returns (AceVault v) {
        VaultConfig memory c = VaultConfig({
            ace: address(ace), asset: address(usdc), curator: curator, guardian: guardian, perfFeeBps: bps, vestWindow: VEST_W, seed: VaultSeed.SEED
        });
        Listing[] memory l = new Listing[](1);
        l[0] = Listing({collateral: address(coll), row: _row(address(record))});
        v = CuratedVaults.viaFactory(vaultFactory, bytes32(++vaultSalt), c, _curated(), l, "Fee", "fVLT");
    }

    /// @dev Book `x` of growth the sync sees, vested past the window and not yet collected.
    function _vestedGain(uint256 x) internal {
        usdc.mint(address(vault), x);
        vault.crank();
        _warpBy(VEST_W + 1);
    }

    /// @dev The asset value of the curator's shares minted since it held `shares0`.
    function _mintedSince(uint256 shares0) internal view returns (uint256) {
        return vault.previewRedeem(vault.balanceOf(curator) - shares0);
    }

    function _set(uint16 bps) internal {
        vm.prank(curator);
        vault.setPerfFee(bps);
    }

    /// @notice A raise collects the vested growth at the old rate first, lifts the high-water to NAV, and charges only later growth at the new one.
    function test_SetPerfFee_ARaiseChargesGrowthAlreadyInNavAtTheOldRate() public {
        vault = _feeVault(1000);
        _lp(alice, LP_CASH);
        _vestedGain(GAIN);
        assertGt(vault.pendingFeeShares(), 0, "premise: growth stands uncollected");
        vm.expectEmit(address(vault));
        emit PerfFeeSet(3000);
        _set(3000);
        assertEq(vault.PERF_FEE_BPS(), 3000, "the rate did not move");
        assertApproxEqRel(_mintedSince(0), GAIN * 1000 / 10_000, 0.001e18, "the growth before the raise was not charged at the old rate");
        assertEq(vault.feeHighWater(), vault.totalAssets(), "the change's collection did not lift the high-water to NAV");
        assertEq(vault.pendingFeeShares(), 0, "a fee stays pending after the change");
        uint256 shares0 = vault.balanceOf(curator);
        _vestedGain(GAIN);
        vault.collectFee();
        assertApproxEqRel(_mintedSince(shares0), GAIN * 3000 / 10_000, 0.001e18, "growth after the raise was not charged at the new rate");
    }

    /// @notice A cut pays the curator the old rate on the vested growth it earned before the cut, and the new rate after.
    function test_SetPerfFee_ACutChargesGrowthAlreadyInNavAtTheOldRate() public {
        vault = _feeVault(3000);
        _lp(alice, LP_CASH);
        _vestedGain(GAIN);
        _set(1000);
        assertApproxEqRel(_mintedSince(0), GAIN * 3000 / 10_000, 0.001e18, "a cut forfeited fee the old rate had earned");
        uint256 shares0 = vault.balanceOf(curator);
        _vestedGain(GAIN);
        vault.collectFee();
        assertApproxEqRel(_mintedSince(shares0), GAIN * 1000 / 10_000, 0.001e18, "growth after the cut was not charged at the new rate");
    }

    /// @notice Under the high-water a raise and a cut each mint nothing and keep the mark, and earning back to it pays no fee at the raised rate.
    function test_SetPerfFee_UnderTheHighWaterAChangeKeepsTheMarkAndMintsNothing() public {
        vault = _feeVault(2000);
        _lp(alice, LP_CASH);
        uint256 loanId = _borrowAs(borrower, BIG_UNITS, P, MIN_TENOR);
        _warpAtLeastTo(_expiry(loanId));
        vm.prank(keeper);
        ace.forceClose(loanId);
        vault.crank();
        (, uint256 s) = ace.lenderUnresolved(address(vault), address(usdc));
        vm.prank(guardian);
        vault.exemptDeadPots(s);
        uint256 h = vault.feeHighWater();
        assertGt(h, vault.totalAssets() + P / 2, "premise: a loss stands under the high-water");
        _set(5000);
        assertEq(vault.feeHighWater(), h, "a raise moved the high-water");
        _set(1);
        assertEq(vault.feeHighWater(), h, "a cut moved the high-water");
        _set(5000);
        assertEq(vault.balanceOf(curator), 0, "a change under the high-water minted fee");
        _vestedGain(h - vault.totalAssets());
        vault.collectFee();
        assertEq(vault.balanceOf(curator), 0, "earning back to the high-water paid fee after a raise");
    }

    /// @notice A vault charging none never starts, and one charging never stops: a change to or from zero is refused, so the high-water stays true.
    function test_SetPerfFee_ZeroIsFixedForLife() public {
        assertEq(vault.PERF_FEE_BPS(), 0, "premise: the rig's vault charges none");
        uint16[4] memory asks = [uint16(1), 1000, 5000, 0];
        for (uint256 i; i < asks.length; ++i) {
            vm.prank(curator);
            vm.expectRevert(AceVault.PerfFeeOutOfBounds.selector);
            vault.setPerfFee(asks[i]);
        }
        vault = _feeVault(1000);
        vm.prank(curator);
        vm.expectRevert(AceVault.PerfFeeOutOfBounds.selector);
        vault.setPerfFee(0);
        assertEq(vault.PERF_FEE_BPS(), 1000, "a refused change moved the rate");
    }

    /// @notice The rate stops at `MAX_PERF_FEE_BPS`, and only the curator moves it: the guardian, an LP and a stranger are refused.
    function test_SetPerfFee_RefusesPastTheCeilingAndAnyoneButTheCurator() public {
        vault = _feeVault(1000);
        uint16 max = vault.MAX_PERF_FEE_BPS();
        vm.prank(curator);
        vm.expectRevert(AceVault.PerfFeeOutOfBounds.selector);
        vault.setPerfFee(max + 1);
        address[3] memory others = [guardian, alice, stranger];
        for (uint256 i; i < others.length; ++i) {
            vm.prank(others[i]);
            vm.expectRevert(IAceVaultDoor.NotCurator.selector);
            vault.setPerfFee(2000);
        }
        _set(max);
        assertEq(vault.PERF_FEE_BPS(), max, "the ceiling itself was refused");
    }

    /// @notice After a change, a deposit mints exactly its preview and `withdraw(maxWithdraw)` clears, over a fee pending at the new rate.
    function test_SetPerfFee_PreviewsHoldOverAFeePendingAtTheNewRate() public {
        vault = _feeVault(1000);
        _lp(alice, LP_CASH);
        _vestedGain(GAIN);
        _set(4000);
        _vestedGain(GAIN);
        assertGt(vault.pendingFeeShares(), 0, "premise: a fee is pending at the new rate");
        uint256 quoted = vault.previewDeposit(10_000e6);
        assertEq(_lp(bob, 10_000e6), quoted, "a deposit minted other than its preview after a change");
        uint256 cash = vault.maxWithdraw(alice);
        assertGt(cash, 0, "premise: alice can withdraw");
        vm.prank(alice);
        vault.withdraw(cash, alice, alice);
    }

    /// @notice THE ACCEPTED RESIDUAL: a gain still vesting at a change pays the new rate once it vests, as the fee is charged on NAV.
    function test_SetPerfFee_AGainStillVestingAtTheChangePaysTheNewRate() public {
        vault = _feeVault(1000);
        _lp(alice, LP_CASH);
        usdc.mint(address(vault), GAIN);
        vault.crank();
        assertApproxEqAbs(vault.unvested(), GAIN, 1, "premise: the gain is still vesting");
        _set(5000);
        assertEq(vault.balanceOf(curator), 0, "a gain still vesting was charged at the change");
        _warpBy(VEST_W + 1);
        vault.collectFee();
        assertApproxEqRel(_mintedSince(0), GAIN * 5000 / 10_000, 0.001e18, "a gain vesting at the change did not pay the new rate");
    }

    // ---- hardening: the sync, the fuzzed split, standing quotes, no growth, no live supply ----

    /// @dev Every quote an LP or a placement reads now, in a fixed order.
    function _quotes() internal view returns (uint256[8] memory) {
        return [
            vault.previewDeposit(10_000e6),
            vault.previewMint(10_000e12),
            vault.previewWithdraw(10_000e6),
            vault.previewRedeem(10_000e12),
            vault.maxWithdraw(alice),
            vault.maxRedeem(alice),
            vault.lendable(),
            vault.totalAssets()
        ];
    }

    /// @dev Every quote reads exactly as `q0` did.
    function _assertQuotes(uint256[8] memory q0, string memory why) internal view {
        uint256[8] memory q = _quotes();
        string[8] memory names =
            [string("previewDeposit"), "previewMint", "previewWithdraw", "previewRedeem", "maxWithdraw", "maxRedeem", "lendable", "totalAssets"];
        for (uint256 i; i < q.length; ++i) {
            assertEq(q[i], q0[i], string.concat(why, ": ", names[i]));
        }
    }

    /// @notice The change syncs first, as every verb that moves value does: a rise no verb has seen is deferred at the change and vests from it.
    /// @notice So it is charged nothing at the change, and once vested it pays the new rate, as any gain vesting at a change does.
    function test_SetPerfFee_SyncsFirstSoAnUnseenRiseVestsFromTheChange() public {
        vault = _feeVault(1000);
        _lp(alice, LP_CASH);
        uint256 nav0 = vault.totalAssets();
        usdc.mint(address(vault), GAIN);
        assertEq(vault.unvested(), 0, "premise: no sync has seen the rise");
        vm.expectEmit(address(vault));
        emit ValueDeferred(GAIN);
        vm.expectEmit(address(vault));
        emit PerfFeeSet(3000);
        _set(3000);
        assertApproxEqAbs(vault.unvested(), GAIN, 1, "the change did not book the unseen rise into the vest");
        assertEq(vault.balanceOf(curator), 0, "a rise deferred at the change was charged at it");
        _warpBy(VEST_W + 1);
        assertEq(vault.totalAssets(), nav0 + GAIN, "the rise did not vest one window after the change");
        vault.collectFee();
        assertApproxEqRel(_mintedSince(0), GAIN * 3000 / 10_000, 0.001e18, "the rise deferred at the change did not pay the new rate");
    }

    /// @notice FUZZED over both rates and two rises: the change mints the old rate's share of the vested rise and lifts the high-water to NAV.
    /// @notice The next vested rise then pays the new rate, each to within a few atoms of rounding.
    function testFuzz_SetPerfFee_TheVestedRiseAtAChangePaysTheOldRate(uint256 oldBps, uint256 newBps, uint256 gain, uint256 later) public {
        oldBps = bound(oldBps, 1, 5000);
        newBps = bound(newBps, 1, 5000);
        gain = bound(gain, 1e6, 2_000_000e6);
        later = bound(later, 1e6, 2_000_000e6);
        vault = _feeVault(uint16(oldBps));
        _lp(alice, LP_CASH);
        _vestedGain(gain);
        _set(uint16(newBps));
        uint256 owed = gain * oldBps / 10_000;
        assertApproxEqAbs(_mintedSince(0), owed, 3 + owed / 1e9, "the vested rise at the change did not pay the old rate");
        assertEq(vault.feeHighWater(), vault.totalAssets(), "the change did not lift the high-water to NAV");
        assertEq(vault.pendingFeeShares(), 0, "a fee stays pending after the change");
        uint256 shares0 = vault.balanceOf(curator);
        _vestedGain(later);
        vault.collectFee();
        owed = later * newBps / 10_000;
        assertApproxEqAbs(_mintedSince(shares0), owed, 3 + owed / 1e9, "the rise after the change did not pay the new rate");
    }

    /// @notice A raise and a cut over a fee pending on vested growth each move no standing quote: every preview, both maxes, lendable and NAV hold exactly.
    /// @dev The old rate's pending shares are minted, so the supply a quote prices against is unchanged and nothing is left pending at the new rate.
    function test_SetPerfFee_AChangeOverAPendingFeeMovesNoStandingQuote() public {
        vault = _feeVault(1000);
        _lp(alice, LP_CASH);
        uint16[2] memory rates = [uint16(5000), 1];
        for (uint256 i; i < rates.length; ++i) {
            _vestedGain(GAIN);
            assertGt(vault.pendingFeeShares(), 0, "premise: a fee is pending on vested growth");
            uint256[8] memory q0 = _quotes();
            _set(rates[i]);
            _assertQuotes(q0, "a change over a pending fee moved a standing quote");
            assertEq(vault.pendingFeeShares(), 0, "a fee stays pending after the change");
        }
    }

    /// @notice A request standing across a change claims exactly what it was worth before it, and the idle it holds back from lending does not move.
    function test_SetPerfFee_AStandingRequestClaimsItsWorthFromBeforeTheChange() public {
        vault = _feeVault(1000);
        uint256 half = _lp(alice, LP_CASH) / 2;
        vm.prank(alice);
        vault.requestExit(half);
        _vestedGain(GAIN);
        assertGt(vault.pendingFeeShares(), 0, "premise: a fee is pending as the request stands");
        uint256 worth = vault.previewRedeem(half);
        uint256 hold = vault.idle() - vault.lendable();
        assertGt(hold, 0, "premise: the request holds idle back");
        _set(5000);
        assertEq(vault.idle() - vault.lendable(), hold, "the change moved the requests' hold");
        vm.prank(alice);
        assertEq(vault.claimExit(half, alice, worth), worth, "the claim paid other than the request's worth before the change");
    }

    /// @notice With no growth since the last collection a change mints nothing, keeps the high-water, leaves nothing pending and moves no quote.
    function test_SetPerfFee_WithNoGrowthAChangeMintsNothingAndMovesNoQuote() public {
        vault = _feeVault(2000);
        _lp(alice, LP_CASH);
        _vestedGain(GAIN);
        vault.collectFee();
        (uint256 hw, uint256 fee) = (vault.feeHighWater(), vault.balanceOf(curator));
        assertGt(fee, 0, "premise: the curator holds fee shares from the last collection");
        uint256[8] memory q0 = _quotes();
        uint16[3] memory rates = [uint16(5000), 1, 2000];
        for (uint256 i; i < rates.length; ++i) {
            _set(rates[i]);
            assertEq(vault.balanceOf(curator), fee, "a change with no growth minted fee");
            assertEq(vault.feeHighWater(), hw, "a change with no growth moved the high-water");
            assertEq(vault.pendingFeeShares(), 0, "a change with no growth left a fee pending");
            _assertQuotes(q0, "a change with no growth moved a quote");
        }
    }

    /// @notice With only the seed's dead shares out, a change mints nothing and stamps the high-water at NAV, so the gain before any LP is never charged.
    /// @notice The first LP's growth then pays the new rate alone.
    function test_SetPerfFee_WithNoLiveSupplyAChangeMintsNothingAndStampsTheMarkAtNav() public {
        vault = _feeVault(1000);
        assertEq(vault.totalSupply(), vault.SEED_SHARES(), "premise: only the seed is out");
        _vestedGain(SEED_GAIN);
        assertGt(vault.totalAssets(), vault.feeHighWater(), "premise: NAV stands over the high-water");
        _set(3000);
        assertEq(vault.balanceOf(curator), 0, "a change with no live supply minted fee");
        assertEq(vault.feeHighWater(), vault.totalAssets(), "a change with no live supply did not stamp the high-water at NAV");
        _lp(alice, LP_CASH);
        _vestedGain(GAIN);
        vault.collectFee();
        assertApproxEqRel(_mintedSince(0), GAIN * 3000 / 10_000, 0.001e18, "the first LP's growth was not charged at the new rate alone");
    }
}
