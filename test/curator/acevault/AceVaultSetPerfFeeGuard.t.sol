// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {AceVault, VaultConfig} from "../../../src/vault/AceVault.sol";
import {Listing} from "../../../src/vault/curated/CuratorTerms.sol";
import {PocDeployConfig} from "../../../src/config/Defaults.sol";
import {CuratedVaults} from "../../utils/CuratedVaults.sol";
import {MockSendHookERC20} from "../../mocks/MockSendHookERC20.sol";
import {ITokenReceiveHook} from "../../mocks/MockHookERC20.sol";
import {CuratorVaultBase} from "../CuratorVaultBase.sol";

/// @title AceVaultSetPerfFeeGuard
/// @notice `setPerfFee` holds the vault's guard: called from inside a guarded vault body, it refuses and moves no rate.
/// @dev The seam is the asset's SENDER hook, fired as the vault pulls this contract's deposit; this contract is the curator.
contract AceVaultSetPerfFeeGuardTest is CuratorVaultBase, ITokenReceiveHook {
    MockSendHookERC20 internal tok;
    AceVault internal v;
    bool internal armed;
    bool internal reentered;
    bytes internal reentryErr;

    /// @dev A 10% fee vault on the hooked asset, this contract its curator, with no collateral listed: no row reads a loan.
    function setUp() public override {
        super.setUp();
        tok = new MockSendHookERC20("Hooked", "HOOK", 6);
        VaultConfig memory cfg = _cfg(1000);
        cfg.asset = address(tok);
        cfg.curator = address(this);
        v = CuratedVaults.make(cfg, RIG_MIN_PRINCIPAL, PocDeployConfig.MIN_COVERAGE_WAD, RIG_TIMELOCK, new Listing[](0), "Hooked", "cHOOK");
        tok.mint(address(this), 10_000e6);
        tok.approve(address(v), type(uint256).max);
        tok.setHookTarget(address(this));
    }

    function onTokenReceived(address, uint256) external override {
        if (!armed) return;
        try v.setPerfFee(3000) {
            reentered = true;
        } catch (bytes memory err) {
            reentryErr = err;
        }
    }

    /// @notice MID-DEPOSIT THE CURATOR'S CHANGE REFUSES AS THE GUARD: the cash is pulled but not yet booked, and a sync there would defer it as a rise.
    function test_SetPerfFee_RefusesReentryMidDeposit() public {
        armed = true;
        v.deposit(1_000e6, address(this));
        assertFalse(reentered, "the change ran inside a guarded vault body");
        assertEq(bytes4(reentryErr), ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector, "the refusal was not the guard's");
        assertEq(v.PERF_FEE_BPS(), 1000, "a refused change still moved the rate");
        assertEq(v.unvested(), 0, "the deposit's own cash was deferred as a rise");
        armed = false;
        v.setPerfFee(3000);
        assertEq(v.PERF_FEE_BPS(), 3000, "the control: outside a body the curator's change stands");
    }
}
