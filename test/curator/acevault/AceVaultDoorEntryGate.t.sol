// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import {AceVault} from "../../../src/vault/AceVault.sol";
import {AceVaultFlows} from "../../../src/vault/libraries/AceVaultFlows.sol";
import {AceVaultDoorRig} from "../vault/AceVaultDoorRig.sol";

/// @dev The lens views these rows read beside the vault's own gates.
interface IDoorGateLens {
    function entryGate(address vault) external view returns (bytes4 reason, uint256 until);
    function troughHoldOf(address vault) external view returns (uint48);
}

/// @title AceVaultDoorEntryGate
/// @notice Door mode at the entry gate: the lens names an open key as the vault does, and a closed or an exempted key as open, with no hold stored.
/// @notice A collect keeps an exemption no settlement has voided.
contract AceVaultDoorEntryGateTest is AceVaultDoorRig {
    uint256 internal constant EXEMPT_SETTLED = 5; // the exemption's word, at its offset from `ace.curatorvault`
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

    function _gl() internal view returns (IDoorGateLens) {
        return IDoorGateLens(address(lens));
    }

    /// @dev The lens's reason, checked against `maxDeposit` and against the verb's own refusal.
    function _parity(bytes4 want) internal returns (uint256 until) {
        bytes4 reason;
        (reason, until) = _gl().entryGate(address(vault));
        assertEq(reason, want, "the lens named another reason");
        assertEq(reason == bytes4(0), vault.maxDeposit(bob) > 0, "the lens's OPEN disagreed with maxDeposit");
        assertEq(_gl().troughHoldOf(address(vault)), _hold(), "troughHoldOf is not the stored hold");
        uint256 snap = vm.snapshotState();
        usdc.mint(bob, 1_000e6);
        vm.startPrank(bob);
        usdc.approve(address(vault), 1_000e6);
        (bool ok, bytes memory err) = address(vault).call(abi.encodeCall(vault.deposit, (1_000e6, bob)));
        vm.stopPrank();
        vm.revertToState(snap);
        assertEq(ok, reason == bytes4(0), "the verb disagreed with the lens");
        if (!ok) assertEq(bytes4(err), reason, "the verb refused with another reason");
    }

    // ---- the lens reads the door's key ----

    /// @notice An open door key with nothing unsold at the hub reads `InventoryUnsold`; its closing return then reads open, with no hold stored.
    function test_DoorEntryGate_AnOpenKeyReadsInventoryUnsoldAndItsClosingReturnReadsOpen() public {
        uint256 loanId = _defaulted();
        _collect(loanId);
        (uint256 hubUnsold,) = ace.lenderUnresolved(address(vault), address(usdc));
        assertEq(hubUnsold, 0, "PREMISE: the pot left the hub for the door");
        assertEq(lens.openSeized(address(vault)), 1, "PREMISE: the door's key is open");
        assertEq(_parity(AceVault.InventoryUnsold.selector), 0, "an open key named a second");
        (uint256 booked,,) = _seized(address(coll));
        _give(address(coll), booked, true);
        assertEq(_hold(), 0, "a door vault's closing return stored a trough hold");
        _parity(bytes4(0));
    }

    // ---- an exemption the collect does not void ----

    /// @notice The guardian exempts a pot standing at the hub; the door's collect of that same pot keeps the exemption, so entry stays open over its key.
    function test_DoorExemption_ACollectOfTheExemptedPotKeepsTheExemption() public {
        uint256 loanId = _defaulted();
        vm.prank(stranger);
        ace.forceClose(loanId);
        vault.crank();
        (,, bool stands) = _refill();
        assertTrue(stands, "PREMISE: the crank counted the fall over the hub's unsold pot");
        (, uint256 s) = ace.lenderUnresolved(address(vault), address(usdc));
        vm.prank(guardian);
        vault.exemptDeadPots(s);
        _collect(loanId);
        (, uint256 s2) = ace.lenderUnresolved(address(vault), address(usdc));
        assertEq(s2, s, "PREMISE: no settlement since the exemption");
        assertEq(lens.openSeized(address(vault)), 1, "PREMISE: the collect opened the door's key");
        assertEq(_word(EXEMPT_SETTLED), s, "the collect of the very pot the exemption covers voided it");
        assertEq(_hold(), 0, "PREMISE: a door vault stores no trough hold");
        _assertCleared("PREMISE: the collect's sync over the exempted pot left the count standing");
        _parity(bytes4(0));
    }
}
