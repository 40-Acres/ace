// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Permit2Missing, Permits} from "../../ace/hub/libraries/Permits.sol";
import {IAllowanceTransfer} from "../../interfaces/IAllowanceTransfer.sol";
import {INftRecoveryPocket} from "../../interfaces/INftRecoveryPocket.sol";
import {IVaultDoor} from "../../interfaces/IVaultDoor.sol";
import {AceVault} from "../AceVault.sol";
import {AceVaultTrackerReads} from "../libraries/AceVaultTrackerReads.sol";

/// @title RecoveriesRouter
/// @notice A recoveries vault's holder router: a one-transaction exit, an opt-in redeposit of pocket cash, and one executor per holder.
/// @notice Each verb acts for one holder, called by it or by the executor it named, and pays cash or mints shares to that holder alone.
/// @notice An exit naming shares refuses while it would pay a standing loss and take no pocket; an executor's also meets the holder's floor per share.
/// @dev Its targets are fixed at construction and it makes no call a caller names; it holds no share and no cash between calls.
/// @dev The redeposit pulls on the holder's Permit2 allowance, its amount and expiry the holder's, never on an ERC-20 approval of this router.
contract RecoveriesRouter is ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    error NotRecoveries(); // the vault runs no recoveries mode, or its door pays it no pockets
    error NotHolderOrExecutor(); // the caller is neither the holder nor the executor the holder named
    error ExitForfeitsPocket(); // a pot is unsold or a collect's batch is open this block: an exit now pays the loss and takes no pocket
    error UnderMinAssets(uint256 assets); // the redeem paid under the caller's minimum
    error UnderExecutorFloor(uint256 assets); // an executor's redeem paid under the holder's floor per share
    error UnderMinShares(uint256 shares); // the redeposit minted under the caller's minimum

    /// @notice A holder's executor and the least its exits pay per share redeemed, in assets scaled by 1e18.
    struct Executor {
        address executor;
        uint96 minAssetsPerShareWad;
    }

    /// @notice `holder` named `executor`, zero clearing it, whose exits pay at least `minAssetsPerShareWad` per share.
    event ExecutorSet(address indexed holder, address indexed executor, uint256 minAssetsPerShareWad);
    /// @notice `by` exited `holder`: the push paid it `pushed`, and `shares` of its redeemed for `assets`.
    event Exited(address indexed holder, address indexed by, uint256 pushed, uint256 shares, uint256 assets);
    /// @notice `by` redeposited for `holder`: the push paid it `pushed`, of which `assets` went back in for `shares`.
    event Redeposited(address indexed holder, address indexed by, uint256 pushed, uint256 assets, uint256 shares);

    uint256 private constant WAD = 1e18;

    address public immutable VAULT; // the recoveries vault
    address public immutable DOOR; // its door, whose pockets the router pushes
    address public immutable PERMIT2; // canonical Permit2, whose allowance the redeposit pulls on
    address public immutable CASH; // the vault's asset, which the pockets pay in
    address internal immutable ACE; // the vault's hub, whose unsold pots shut the exit

    mapping(address holder => Executor) public executorOf;

    /// @param vault A recoveries AceVault, whose door pays pockets and names it.
    constructor(address vault) {
        address door = AceVault(vault).DOOR();
        if (door == address(0) || !AceVaultTrackerReads.recoveriesOf(vault)) revert NotRecoveries();
        if (!INftRecoveryPocket(door).RECOVERIES() || IVaultDoor(door).VAULT() != vault) revert NotRecoveries();
        if (Permits.PERMIT2.code.length == 0) revert Permit2Missing();
        (VAULT, DOOR, PERMIT2, CASH, ACE) = (vault, door, Permits.PERMIT2, AceVault(vault).asset(), AceVault(vault).ACE());
    }

    /// @notice Name `executor` to exit and redeposit for the caller, replacing any before it; zero names none.
    /// @param executor The executor.
    /// @param minAssetsPerShareWad The least an exit by it pays per share redeemed, in assets scaled by 1e18.
    function setExecutor(address executor, uint256 minAssetsPerShareWad) external nonReentrant {
        executorOf[msg.sender] = Executor(executor, SafeCast.toUint96(minAssetsPerShareWad));
        emit ExecutorSet(msg.sender, executor, minAssetsPerShareWad);
    }

    /// @notice Push `holder` its slices of `accounts`, then redeem `shares` of its to it on its share allowance to this router. The holder or its executor.
    /// @notice Refuses `ExitForfeitsPocket` when it names shares in a forfeit window, under `minAssets`, and for an executor under the holder's floor.
    /// @param holder Whose pockets and shares.
    /// @param accounts The pockets, strictly ascending; empty pushes none.
    /// @param shares The shares to redeem; zero redeems none.
    /// @param minAssets The least the redeem pays.
    /// @return pushed The cash the push paid the holder.
    /// @return assets The cash the redeem paid the holder.
    function exit(address holder, address[] calldata accounts, uint256 shares, uint256 minAssets)
        external
        nonReentrant
        returns (uint256 pushed, uint256 assets)
    {
        uint256 floorWad = _actingFor(holder);
        if (shares != 0 && exitForfeitsPocket()) revert ExitForfeitsPocket();
        pushed = _push(holder, accounts);
        assets = IERC4626(VAULT).redeem(shares, holder, holder);
        if (assets < minAssets) revert UnderMinAssets(assets);
        if (assets < Math.mulDiv(shares, floorWad, WAD)) revert UnderExecutorFloor(assets);
        emit Exited(holder, msg.sender, pushed, shares, assets);
    }

    /// @notice Push `holder` its slices of `accounts`, then deposit what that paid it, up to `maxDeposit`, back in for it. The holder or its executor.
    /// @notice The cash is pulled from the holder on its Permit2 allowance; what entry will not take, or would mint no share for, stays with it.
    /// @notice Refuses `UnderMinShares` when it mints under `minShares`, a redeposit that deposits nothing included.
    /// @param holder Whose pockets, cash and shares.
    /// @param accounts The pockets, strictly ascending; empty pushes none.
    /// @param minShares The least the deposit mints; zero bounds nothing.
    /// @return pushed The cash the push paid the holder, measured on its balance.
    /// @return assets The part of it deposited.
    /// @return shares The shares minted to the holder.
    function redeposit(address holder, address[] calldata accounts, uint256 minShares)
        external
        nonReentrant
        returns (uint256 pushed, uint256 assets, uint256 shares)
    {
        _actingFor(holder);
        IERC20 cash = IERC20(CASH);
        IERC4626 vault = IERC4626(VAULT);
        uint256 held = cash.balanceOf(holder);
        _push(holder, accounts);
        pushed = cash.balanceOf(holder) - held;
        assets = Math.min(pushed, vault.maxDeposit(holder));
        if (assets != 0 && vault.previewDeposit(assets) != 0) {
            IAllowanceTransfer(PERMIT2).transferFrom(holder, address(this), SafeCast.toUint160(assets), CASH);
            cash.forceApprove(VAULT, assets);
            shares = vault.deposit(assets, holder);
        } else {
            assets = 0;
        }
        if (shares < minShares) revert UnderMinShares(shares);
        emit Redeposited(holder, msg.sender, pushed, assets, shares);
    }

    /// @notice Whether an exit now pays a standing loss and takes no pocket: a pot unsold at the hub or the door, or a collect's batch open this block.
    /// @notice It is the unsold leg of the vault's own entry gate, by the one reader `AceVaultLens.exitForfeitsPocket` also runs.
    function exitForfeitsPocket() public view returns (bool) {
        return AceVaultTrackerReads.unsoldOf(VAULT, ACE, CASH);
    }

    /// @dev The floor binding the caller acting for `holder`: none for the holder itself, else its named executor's; anyone else refuses.
    function _actingFor(address holder) private view returns (uint256 floorWad) {
        if (msg.sender == holder) return 0;
        Executor memory named = executorOf[holder];
        if (msg.sender != named.executor) revert NotHolderOrExecutor();
        return named.minAssetsPerShareWad;
    }

    /// @dev Push `holder` its slices of `accounts` through the door, as the one holder named; an empty list makes no call.
    function _push(address holder, address[] calldata accounts) private returns (uint256) {
        if (accounts.length == 0) return 0;
        address[] memory holders = new address[](1);
        holders[0] = holder;
        return INftRecoveryPocket(DOOR).push(accounts, holders);
    }
}
