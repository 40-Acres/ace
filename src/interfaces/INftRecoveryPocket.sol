// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

/// @notice One seized account's pocket: the batch its collect opened, the collect's block, the sale's cash, and the supply that block ended with.
struct Pocket {
    uint48 batch; // the vault's batch the collect opened or shared
    uint48 at; // the collect's block, whose end-of-block holders the pocket pays
    uint128 cash; // the sale's cash, credited at the fill; zero before it and on a void pocket
    bool voided; // no holder to pay: the fill sends the cash to NAV
    uint256 supply; // the tracked supply block `at` ended with, read at the fill
}

/// @title INftRecoveryPocket
/// @notice A recoveries door's pockets: a seized stake's sale cash, owed to the vault's holders at the end of the collect's block, pro rata.
/// @notice A holder's slice is `cash * balanceAt(holder, at) / supply`, floored; claimed by the holder, or pushed to it in cash or vault shares.
/// @notice A pocket over no tracked share at its collect or at its block's end, or whose batch moved off that block, is void: its cash goes to NAV.
/// @dev Every account list is strictly ascending, so no list names a pocket twice.
interface INftRecoveryPocket {
    error PocketOpening(); // a fill in the collect's own block, whose holders are not yet final
    error NotAscending(); // an account list not strictly ascending
    error ClaimToDoor(); // a claim paid to the door itself, which would leave the slice a stray
    error OwnerNotCurator(); // a recoveries door lends only while the terms' owner is the vault's curator
    error NotRecoveriesVault(); // the vault runs no recoveries mode: a collect would close the key with no holder to pay

    /// @notice A collect opened `account`'s pocket on `batch` at block `atBlock`; void at once when no tracked share stood.
    event PocketOpened(address indexed account, uint256 batch, uint256 atBlock, bool voided);
    /// @notice A sale's `cash` was credited to `account`'s pocket, owed pro rata over `supply`.
    event PocketFilled(address indexed account, uint256 cash, uint256 supply);
    /// @notice A sale's `cash` went to NAV, `account`'s pocket being void.
    event PocketVoided(address indexed account, uint256 cash);
    /// @notice `holder` claimed `amount` to `to`.
    event PocketClaimed(address indexed holder, address indexed to, uint256 amount);
    /// @notice A push sent `holder` `amount`, or failed and left it owed when `paid` is false.
    event PocketPushed(address indexed holder, uint256 amount, bool paid);
    /// @notice A share push deposited `assets` of `holder`'s slices into the vault for `shares`.
    event PocketPushedShares(address indexed holder, uint256 assets, uint256 shares);
    /// @notice The sweep returned `cash` the pockets did not owe to NAV.
    event StraysSwept(uint256 cash);

    /// @notice Whether this door runs recovery pockets.
    function RECOVERIES() external view returns (bool);

    /// @notice Pay the caller its owed slice of each account's pocket, in one transfer to `to`.
    /// @param accounts The pockets, strictly ascending.
    /// @param to Where the cash goes; never the door.
    /// @return amount The cash paid.
    function claim(address[] calldata accounts, address to) external returns (uint256 amount);

    /// @notice Pay each holder its owed slices in one transfer; a transfer that fails leaves that holder's slices owed. PERMISSIONLESS.
    /// @param accounts The pockets, strictly ascending.
    /// @param holders The holders; a repeat is owed nothing once its first entry has paid.
    /// @return total The cash paid.
    function push(address[] calldata accounts, address[] calldata holders) external returns (uint256 total);

    /// @notice Pay each holder its owed slices as vault shares, one deposit each; a holder entry would refuse is skipped. THE TERMS' OWNER OR OPERATOR.
    /// @param accounts The pockets, strictly ascending.
    /// @param holders The holders; the door is skipped.
    /// @return total The cash deposited.
    function pushShares(address[] calldata accounts, address[] calldata holders) external returns (uint256 total);

    /// @notice Return the door's cash over what its pockets owe to the vault's NAV. PERMISSIONLESS.
    /// @return stray The cash returned.
    function sweepToNav() external returns (uint256 stray);

    /// @notice `account`'s pocket.
    function pocket(address account) external view returns (Pocket memory);

    /// @notice What `holder` is owed now from each pocket, in the list's order.
    /// @param accounts The pockets, strictly ascending.
    function owed(address holder, address[] calldata accounts) external view returns (uint256[] memory each);

    /// @notice The cash every pocket still owes, claimed or not.
    function pocketOwed() external view returns (uint256);
}
