// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "forge-std/interfaces/IERC20.sol";

/// @notice ERC20 calls that tolerate tokens with no return value (USDT) and treat a call to an
///         address with no code as a failure.
library SafeTransfer {
    error TransferFailed(address token);
    error ApproveFailed(address token);

    function safeTransfer(IERC20 token, address to, uint256 amount) internal {
        if (!_call(address(token), abi.encodeCall(IERC20.transfer, (to, amount)))) {
            revert TransferFailed(address(token));
        }
    }

    /// @dev Approves to zero first if needed, for tokens like USDT that refuse a nonzero to
    ///      nonzero change.
    function forceApprove(IERC20 token, address spender, uint256 amount) internal {
        if (!_call(address(token), abi.encodeCall(IERC20.approve, (spender, amount)))) {
            if (
                !_call(address(token), abi.encodeCall(IERC20.approve, (spender, 0)))
                    || !_call(address(token), abi.encodeCall(IERC20.approve, (spender, amount)))
            ) revert ApproveFailed(address(token));
        }
    }

    function _call(address token, bytes memory data) private returns (bool ok) {
        bytes memory ret;
        (ok, ret) = token.call(data);
        // Success means: the call did not revert, and it either returned `true` or returned
        // nothing from an address that has code.
        ok = ok && (ret.length == 0 ? token.code.length != 0 : (ret.length == 32 && abi.decode(ret, (bool))));
    }
}
