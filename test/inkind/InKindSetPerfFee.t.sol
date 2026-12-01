// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import {AceVault} from "../../src/vault/AceVault.sol";
import {InKindRig} from "./InKindRig.sol";

/// @title InKindSetPerfFee
/// @notice In kind, a fee change charges the vested rise at the old rate, and the shares it mints are tracked to the curator like any fee mint.
/// @notice A pot settled after the change credits those shares pro rata beside the LP's.
contract InKindSetPerfFeeTest is InKindRig {
    uint256 internal constant GAIN = 20_000e6;

    function _setFee(uint16 bps) internal {
        vm.prank(curator);
        AceVault(address(vault)).setPerfFee(bps);
    }

    /// @notice The change mints the old rate's share of the vested rise to the curator, tracked from its block; the tracked supply is the LP's plus it.
    /// @notice A pot that comes home after the change then credits the curator's fee shares and the LP's pro rata to that supply.
    function test_InKind_AChangeChargesTheOldRateAndItsFeeSharesShareTheNextPot() public {
        vault = _deploy(_cfg(1_000), _ik(), _listings());
        uint256 sa = _lp(alice, LP_CASH);
        usdc.mint(address(vault), GAIN);
        vault.crank();
        _warpBy(VEST_W + 1);
        assertGt(vault.pendingFeeShares(), 0, "premise: the vested rise owes a fee");
        _setFee(4_000);
        assertEq(AceVault(address(vault)).PERF_FEE_BPS(), 4_000, "the rate did not move");
        uint256 fee = vault.balanceOf(curator);
        assertApproxEqRel(vault.previewRedeem(fee), GAIN * 1_000 / 10_000, 0.001e18, "the vested rise was not charged at the old rate");
        assertEq(_tracked(curator), fee, "the change's fee shares are not tracked to the curator");
        assertEq(_trackedSupply(), sa + fee, "the tracked supply is not the LP's shares plus the change's fee shares");
        _nextBlock();
        uint256 pot = _defaultAndCollect(_open(address(tokA)));
        assertEq(vault.balanceOf(curator), fee, "premise: nothing past the change minted the curator more fee");
        _nextBlock();
        uint256 toAlice = _claim(alice, address(tokA));
        uint256 toCurator = _claim(curator, address(tokA));
        assertEq(toCurator, pot * fee / (sa + fee), "the curator's credit is not its fee shares' share of the pot");
        assertEq(toAlice, pot * sa / (sa + fee), "the LP's credit is not its shares' share of the pot");
    }
}
