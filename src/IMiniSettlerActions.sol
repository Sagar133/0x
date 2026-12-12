// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ISignatureTransfer} from "./interfaces/ISignatureTransfer.sol";

/// @notice Action "signatures". Nothing implements this interface: each action is encoded as
///         `abi.encodeCall(IMiniSettlerActions.X, (...))` and the selector is used as a dispatch tag.
///
///         Argument order rules (same as 0x Settler): `recipient` first, `minBuyAmount` last.
///         Actions that spend a Permit2 signature ("VIP" actions and TRANSFER_FROM) may only be
///         the first action.
interface IMiniSettlerActions {
    /// @dev Pull the taker's tokens with a Permit2 signature and send them to `recipient`
    ///      (usually the settler itself, or a pool that is paid up front).
    function TRANSFER_FROM(address recipient, ISignatureTransfer.PermitTransferFrom memory permit, bytes memory sig)
        external;

    /// @dev Sell `bps` of the settler's balance of the path's first token through UniswapV3.
    ///      Path: tokenIn (20) | fee (3) | tokenOut (20) [| fee (3) | tokenOut (20) ...]
    function UNISWAPV3(address recipient, uint256 bps, bytes memory path, uint256 minBuyAmount) external;

    /// @dev Sell the full permit amount through UniswapV3 with no custody: the first pool is paid
    ///      straight from the taker's wallet by Permit2 inside the swap callback.
    function UNISWAPV3_VIP(
        address recipient,
        ISignatureTransfer.PermitTransferFrom memory permit,
        bytes memory path,
        bytes memory sig,
        uint256 minBuyAmount
    ) external;

    /// @dev Call `target` with `data`, after writing `bps` of the settler's `sellToken` balance
    ///      into `data` at byte `offset` and approving `target` to spend it.
    function BASIC(address sellToken, uint256 bps, address target, uint256 offset, bytes memory data) external;
}
