// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {MulDiv} from "src/math/MulDiv.sol";

/// @dev Gas of the library call itself (inlined), measured with `gasleft()` around the call.
///      Inputs come from storage-free function arguments so the optimizer cannot fold them.
contract MulDivGasTest is Test {
    function _measure(uint256 x, uint256 y, uint256 d, bool up) internal view returns (uint256 used, uint256 z) {
        uint256 g = gasleft();
        z = up ? MulDiv.mulDivUp(x, y, d) : MulDiv.mulDiv(x, y, d);
        used = g - gasleft();
    }

    function test_gas() public {
        uint256 max = type(uint256).max;
        (uint256 g1,) = _measure(1e18, 3e18, 7e17, false);
        (uint256 g2,) = _measure(max, max - 1, max, false);
        (uint256 g3,) = _measure(max, (1 << 250) + 12345, 3 << 250, false);
        (uint256 g4,) = _measure(max - 1, max - 2, max, true);
        emit log_named_uint("mulDiv   fast path (no high word)", g1);
        emit log_named_uint("mulDiv   512-bit path, odd d", g2);
        emit log_named_uint("mulDiv   512-bit path, d = 3 * 2^250", g3);
        emit log_named_uint("mulDivUp 512-bit path", g4);
    }
}
