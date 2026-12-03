// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

/// @title IAllowanceTransfer, the AllowanceTransfer subset of canonical Permit2 a periphery pulls through
/// @notice Vendored interface only: the implementation is the immutable contract at the canonical address.
/// @dev An owner sets the allowance on Permit2 itself, with an amount and an expiry; the spender then pulls against it, never past either.
interface IAllowanceTransfer {
    /// @notice `owner`'s allowance of `token` to `spender`: what is left of it, when it lapses, and its permit nonce.
    function allowance(address owner, address token, address spender) external view returns (uint160 amount, uint48 expiration, uint48 nonce);

    /// @notice Move `amount` of `token` from `from` to `to` on the caller's allowance from `from`; past its expiry or over its amount it reverts.
    function transferFrom(address from, address to, uint160 amount, address token) external;
}
