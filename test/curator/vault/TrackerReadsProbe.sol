// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import {AceVaultTrackerReads} from "../../../src/vault/libraries/AceVaultTrackerReads.sol";

/// @notice `AceVaultTrackerReads`, an internal library, exposed one external view a read, for a suite to call over any vault.
contract TrackerReadsProbe {
    function recoveriesOf(address vault) external view returns (bool) {
        return AceVaultTrackerReads.recoveriesOf(vault);
    }

    function batchOf(address vault) external view returns (uint256 batch, uint256 at) {
        return AceVaultTrackerReads.batchOf(vault);
    }

    function balanceAt(address vault, address holder, uint256 blockNumber) external view returns (uint256) {
        return AceVaultTrackerReads.balanceAt(vault, holder, blockNumber);
    }

    function supplyAt(address vault, uint256 batch) external view returns (uint256 at, uint256 supply) {
        return AceVaultTrackerReads.supplyAt(vault, batch);
    }
}
