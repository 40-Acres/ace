// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import {Vm} from "forge-std/Vm.sol";
import {AceVault} from "../../src/vault/AceVault.sol";
import {VaultConfig} from "../../src/vault/libraries/AceVaultFlows.sol";
import {BandDials, BandedCuratorTerms} from "../../src/vault/curated/BandedCuratorTerms.sol";
import {Listing} from "../../src/vault/curated/CuratorTerms.sol";
import {CuratedVaults} from "./CuratedVaults.sol";
import {VaultSeed} from "./VaultSeed.sol";

/// @notice A door-mode AceVault on `BandedCuratorTerms`, deployed the way `CuratedVaults.directDoor` deploys the plain terms.
library BandedVaults {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    /// @notice The ruled AERO dials: band 3000, target 4000, stop 1000, eps 100, cut 100.
    function ruled() internal pure returns (BandDials memory) {
        return BandDials({bandBps: 3000, targetBps: 4000, stopBps: 1000, floorEpsBps: 100, protocolBps: 100});
    }

    /// @notice The banded terms at the address the caller's next create but one takes, then the door vault naming them.
    function directDoor(VaultConfig memory cfg, CuratedVaults.Terms memory t, Listing[] memory l, BandDials memory d, string memory name, string memory symbol)
        internal
        returns (AceVault v)
    {
        address predicted = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        BandedCuratorTerms bt = new BandedCuratorTerms(CuratedVaults.termsConfigDoor(predicted, cfg, t), l, d);
        VaultSeed.fund(cfg, predicted);
        v = new AceVault(cfg, CuratedVaults.product(address(bt), t.timelock), CuratedVaults.caps(predicted, l, t.rowCap), name, symbol);
        require(address(v) == predicted, "BandedVaults: the door vault landed off its predicted address");
    }
}
