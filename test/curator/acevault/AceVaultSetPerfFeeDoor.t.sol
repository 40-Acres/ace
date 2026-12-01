// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import {AceVaultFlows, Terms, VaultConfig} from "../../../src/vault/libraries/AceVaultFlows.sol";
import {IAceVaultDoor} from "../../../src/interfaces/IAceVaultDoor.sol";
import {AceVaultDoorRig} from "../vault/AceVaultDoorRig.sol";

/// @title AceVaultSetPerfFeeDoor
/// @notice Door mode: a fee change while a loss over unsold goods stands mints nothing and moves neither the high-water nor the door's count.
/// @notice The climb back to the high-water then charges nothing at the new rate, and the income past it pays the new rate.
contract AceVaultSetPerfFeeDoorTest is AceVaultDoorRig {
    uint256 internal constant P = 40_000e6; // a loan of 4% of NAV
    uint256 internal constant BIG = 80_000e18; // twice the principal's units at the record's 2 USDC
    uint256 internal constant REFILL = 11; // the refill's word, at its offset from `ace.curatorvault`

    /// @dev Swap the rig's vault for a door vault charging `bps`, with alice as its LP.
    function _feeVault(uint16 bps) internal {
        VaultConfig memory cfg = _cfg();
        cfg.perfFeeBps = bps;
        (vault, terms, door) = _deployDoor(cfg, _pc(), _caps(ROW, UNCAPPED, UNCAPPED));
        dv = IAceVaultDoor(address(vault));
        _setDoorTerms(address(coll), record);
        _lp(alice, LP_CASH);
    }

    /// @dev The refill's word: the deficit, the burnt gain, and whether a counted fall stands.
    function _refill() internal view returns (uint256 deficit, uint256 burnt, bool stands) {
        bytes32[] memory s = new bytes32[](1);
        s[0] = bytes32(uint256(AceVaultFlows.ROOT) + REFILL);
        uint256 w = uint256(vault.extsload(s)[0]);
        (deficit, burnt, stands) = (uint120(w), uint120(w >> 120), (w >> 240) & 1 != 0);
    }

    /// @dev The loan `P` against `BIG`, its fee seen by a crank so it has vested by the expiry, then the clock past it.
    function _lapse() internal returns (uint256 loanId) {
        terms.setTerms(_doorMarket(address(coll), record), Terms({units: BIG, principal: P, tenor: 0, minBufferWad: 0}));
        loanId = _borrowAs(borrower, address(coll), BIG, P);
        vault.crank();
        _warpTo(read.loan(loanId).expiry + 1);
    }

    function _set(uint16 bps) internal {
        vm.prank(curator);
        vault.setPerfFee(bps);
    }

    /// @notice A raise while the door holds the goods keeps the count, the mark and the curator's balance; the refill then charges only past the mark.
    function test_Door_ARaiseDuringAnOpenKeyKeepsTheCountAndTheMark() public {
        _feeVault(2_000);
        uint256 loanId = _lapse();
        vault.crank();
        uint256 hw = vault.feeHighWater();
        assertEq(hw, vault.totalAssets(), "premise: the fee is collected up to NAV before the default");
        _collect(loanId);
        (uint256 booked,,) = _seized(address(coll));
        (uint256 deficit, uint256 burnt, bool stands) = _refill();
        assertTrue(stands, "premise: the collect stands the loss");
        assertGt(deficit, 0, "premise: the fall is counted");
        uint256 cur0 = vault.balanceOf(curator);
        _set(5_000);
        (uint256 deficit1, uint256 burnt1, bool stands1) = _refill();
        assertEq(deficit1, deficit, "the change moved the deficit");
        assertEq(burnt1, burnt, "the change moved the burnt gain");
        assertTrue(stands1, "the change cleared the standing loss");
        assertEq(vault.feeHighWater(), hw, "the change moved the high-water");
        assertEq(vault.balanceOf(curator), cur0, "a change under the high-water minted fee");
        _give(address(coll), deficit, false);
        assertEq(vault.totalAssets(), hw, "the climb back did not return NAV to the high-water");
        assertEq(vault.balanceOf(curator), cur0, "the climb back charged a fee at the raised rate");
        uint256 rest = booked - deficit + 5_000e6;
        _give(address(coll), rest, true);
        uint256 fee = vault.previewRedeem(vault.balanceOf(curator) - cur0);
        assertApproxEqAbs(fee, rest * 5_000 / 10_000, 3, "the income past the high-water did not pay the raised rate");
    }
}
