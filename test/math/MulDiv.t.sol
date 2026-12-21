// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {MulDiv} from "src/math/MulDiv.sol";

/// @dev External wrapper so reverts can be caught with try/catch and compared.
contract MulDivHarness {
    function mulDiv(uint256 x, uint256 y, uint256 d) external pure returns (uint256) {
        return MulDiv.mulDiv(x, y, d);
    }

    function mulDivUp(uint256 x, uint256 y, uint256 d) external pure returns (uint256) {
        return MulDiv.mulDivUp(x, y, d);
    }

    function mul512(uint256 x, uint256 y) external pure returns (uint256 hi, uint256 lo) {
        return MulDiv.mul512(x, y);
    }

    function roundUp(uint256 z, bool up) external pure returns (uint256) {
        return MulDiv.roundUp(z, up);
    }
}

/// @dev Deliberately naive reference: schoolbook multiplication in 128-bit limbs and
///      bit-by-bit long division. Slow, but each step is simple enough to check by eye, and it
///      shares no tricks (CRT, modular inverse) with the optimized code.
library Reference {
    function mul512(uint256 x, uint256 y) internal pure returns (uint256 hi, uint256 lo) {
        unchecked {
            uint256 x1 = x >> 128;
            uint256 x0 = x & type(uint128).max;
            uint256 y1 = y >> 128;
            uint256 y0 = y & type(uint128).max;

            uint256 p00 = x0 * y0;
            uint256 p01 = x0 * y1;
            uint256 p10 = x1 * y0;
            uint256 p11 = x1 * y1;

            // middle = p01 + p10 + (p00 >> 128), may carry into bit 256
            uint256 mid = p01 + (p00 >> 128);
            uint256 carry = mid < p01 ? 1 : 0;
            uint256 mid2 = mid + p10;
            carry += mid2 < mid ? 1 : 0;

            lo = (mid2 << 128) | (p00 & type(uint128).max);
            hi = p11 + (mid2 >> 128) + (carry << 128);
        }
    }

    /// @return ok false if d == 0 or the quotient needs more than 256 bits
    /// @return q floor([hi lo] / d)
    /// @return r [hi lo] mod d
    function div512(uint256 hi, uint256 lo, uint256 d) internal pure returns (bool ok, uint256 q, uint256 r) {
        if (d == 0) return (false, 0, 0);
        ok = true;
        unchecked {
            for (uint256 i = 512; i > 0; --i) {
                uint256 bitIndex = i - 1;
                uint256 bit = bitIndex >= 256 ? (hi >> (bitIndex - 256)) & 1 : (lo >> bitIndex) & 1;
                // r < d <= 2^256 - 1, so (r << 1) | bit < 2^257: track the 257th bit.
                bool top = (r >> 255) == 1;
                r = (r << 1) | bit;
                if (top || r >= d) {
                    r -= d; // wraps correctly: the true value is < 2d
                    if (bitIndex >= 256) ok = false; // quotient bit above 2^255
                    else q |= 1 << bitIndex;
                }
            }
        }
    }
}

contract MulDivTest is Test {
    MulDivHarness h = new MulDivHarness();
    uint256 constant MAX = type(uint256).max;

    // ------------------------------------------------------------------ helpers

    function _try(bool up, uint256 x, uint256 y, uint256 d) internal view returns (bool ok, uint256 z) {
        bytes memory err;
        if (up) {
            try h.mulDivUp(x, y, d) returns (uint256 r) {
                return (true, r);
            } catch (bytes memory e) {
                err = e;
            }
        } else {
            try h.mulDiv(x, y, d) returns (uint256 r) {
                return (true, r);
            } catch (bytes memory e) {
                err = e;
            }
        }
        // The only acceptable failure is our own error. A Panic or empty revert would be a bug.
        assertEq(err, abi.encodeWithSelector(MulDiv.MulDivFailed.selector), "unexpected revert reason");
        return (false, 0);
    }

    function _reference(uint256 x, uint256 y, uint256 d)
        internal
        pure
        returns (bool okDown, uint256 down, bool okUp, uint256 up)
    {
        (uint256 hi, uint256 lo) = Reference.mul512(x, y);
        uint256 r;
        (okDown, down, r) = Reference.div512(hi, lo, d);
        if (!okDown) return (false, 0, false, 0);
        if (r == 0) return (true, down, true, down);
        (okUp, up) = down == MAX ? (false, 0) : (true, down + 1);
    }

    /// Spread fuzz inputs over all magnitudes. Uniform uint256 inputs are almost always huge, and
    /// then the fast path, small divisors, and exact-fit boundaries are rarely tested.
    function _shape(uint256 v, uint256 seed) internal pure returns (uint256) {
        uint256 bits = seed % 257;
        return bits == 256 ? v : v & ((uint256(1) << bits) - 1);
    }

    // ------------------------------------------------------------------ differential: Solidity reference

    function testFuzz_mul512_matchesReference(uint256 x, uint256 y) public view {
        (uint256 hi, uint256 lo) = h.mul512(x, y);
        (uint256 rhi, uint256 rlo) = Reference.mul512(x, y);
        assertEq(hi, rhi, "hi");
        assertEq(lo, rlo, "lo");
    }

    function testFuzz_matchesReference(uint256 x, uint256 y, uint256 d, uint256 sx, uint256 sy, uint256 sd)
        public
        view
    {
        x = _shape(x, sx);
        y = _shape(y, sy);
        d = _shape(d, sd);
        (bool okDown, uint256 down, bool okUp, uint256 up) = _reference(x, y, d);

        (bool ok, uint256 z) = _try(false, x, y, d);
        assertEq(ok, okDown, "floor: revert mismatch");
        assertEq(z, down, "floor: value mismatch");

        (ok, z) = _try(true, x, y, d);
        assertEq(ok, okUp, "ceil: revert mismatch");
        assertEq(z, up, "ceil: value mismatch");
    }

    /// Inputs built so the true quotient is near 2^256, the boundary where the overflow check and
    /// the folding of `hi` into `lo` matter most.
    function testFuzz_nearOverflowBoundary(uint256 q, uint256 d, uint256 r) public view {
        d = bound(d, 2, MAX);
        q = bound(q, MAX - 1000, MAX);
        r = r % d;
        // Pick x, y with x*y close to q*d + r: x = d, y = q gives exactly q*d. Then also test
        // neighbours of y, which cross the boundary.
        for (uint256 dy; dy < 3; ++dy) {
            uint256 y = q - dy;
            (bool okDown, uint256 down, bool okUp, uint256 up) = _reference(d, y, d - (r % 2));
            (bool ok, uint256 z) = _try(false, d, y, d - (r % 2));
            assertEq(ok, okDown);
            assertEq(z, down);
            (ok, z) = _try(true, d, y, d - (r % 2));
            assertEq(ok, okUp);
            assertEq(z, up);
        }
    }

    // ------------------------------------------------------------------ algebraic properties

    /// floor * d <= x*y < (floor + 1) * d, checked in 512-bit arithmetic.
    function testFuzz_floorBrackets(uint256 x, uint256 y, uint256 d, uint256 sx, uint256 sy, uint256 sd) public view {
        x = _shape(x, sx);
        y = _shape(y, sy);
        d = _shape(d, sd);
        (bool ok, uint256 z) = _try(false, x, y, d);
        if (!ok) return;
        (uint256 phi, uint256 plo) = Reference.mul512(x, y);
        (uint256 lhi, uint256 llo) = Reference.mul512(z, d);
        assertTrue(_le(lhi, llo, phi, plo), "floor * d > x*y");
        // (z+1)*d = z*d + d
        (uint256 uhi, uint256 ulo) = _add(lhi, llo, d);
        assertTrue(_lt(phi, plo, uhi, ulo), "x*y >= (floor+1) * d");
    }

    /// ceil - floor is 0 if d divides x*y, else 1.
    function testFuzz_ceilMinusFloor(uint256 x, uint256 y, uint256 d) public view {
        (bool okD, uint256 down) = _try(false, x, y, d);
        (bool okU, uint256 up) = _try(true, x, y, d);
        if (!okU) return;
        assertTrue(okD, "ceil fits but floor reverts");
        assertEq(up - down, mulmod(x, y, d) == 0 ? 0 : 1);
    }

    /// Commutative in x and y.
    function testFuzz_commutative(uint256 x, uint256 y, uint256 d) public view {
        (bool ok1, uint256 a) = _try(false, x, y, d);
        (bool ok2, uint256 b) = _try(false, y, x, d);
        assertEq(ok1, ok2);
        assertEq(a, b);
    }

    // ------------------------------------------------------------------ differential: Python big ints

    /// Independent oracle: Python computes floor/ceil with exact integers.
    /// forge-config: default.fuzz.runs = 300
    function testFuzz_matchesPython(uint256 x, uint256 y, uint256 d, uint256 sx, uint256 sy, uint256 sd) public {
        x = _shape(x, sx);
        y = _shape(y, sy);
        d = _shape(d, sd);
        string[] memory cmd = new string[](5);
        cmd[0] = "python3";
        cmd[1] = "test/oracle/muldiv.py";
        cmd[2] = vm.toString(x);
        cmd[3] = vm.toString(y);
        cmd[4] = vm.toString(d);
        (bool okDown, uint256 down, bool okUp, uint256 up) = abi.decode(vm.ffi(cmd), (bool, uint256, bool, uint256));

        (bool ok, uint256 z) = _try(false, x, y, d);
        assertEq(ok, okDown, "floor: revert mismatch vs python");
        assertEq(z, down, "floor: value mismatch vs python");
        (ok, z) = _try(true, x, y, d);
        assertEq(ok, okUp, "ceil: revert mismatch vs python");
        assertEq(z, up, "ceil: value mismatch vs python");
    }

    // ------------------------------------------------------------------ hand-picked edge cases

    function test_edgeCases() public view {
        // d == 0 reverts in both modes, including when x*y == 0.
        _expectFail(0, 0, 0);
        _expectFail(1, 1, 0);
        // Fast path (no high word).
        _expect(6, 7, 4, 10, 11);
        _expect(0, MAX, 1, 0, 0);
        // max * max / max = max exactly.
        _expect(MAX, MAX, MAX, MAX, MAX);
        // Product needs 512 bits, quotient fits exactly: max * (max - 1) / max = max - 1.
        _expect(MAX, MAX - 1, MAX, MAX - 1, MAX - 1);
        // Product needs 512 bits and the quotient (about 2^257) does not fit.
        _expectFail(MAX, MAX, 1 << 255);
        // Quotient is exactly 2^256: must revert.
        _expectFail(1 << 255, 4, 2);
        // floor fits at exactly 2^256 - 1 with remainder 2, so ceil overflows.
        // 23 * y = 3 * (2^256 - 1) + 2 (found by search; see commit message).
        uint256 y = 15103315987476025490030998044611466241730867565083551831233597914075625605209;
        (bool ok, uint256 z) = _try(false, 23, y, 3);
        assertTrue(ok);
        assertEq(z, MAX);
        (ok,) = _try(true, 23, y, 3);
        assertFalse(ok, "ceil should overflow");
        // Divisor with 250 factors of two exercises the `twos` folding of the high word.
        // Expected values computed with Python big ints.
        _expect(
            MAX,
            (1 << 250) + 12345,
            3 << 250,
            38597363079105398474523661669562635951089994888546854679819194669304376810004,
            38597363079105398474523661669562635951089994888546854679819194669304376810005
        );
    }

    function _refFloor(uint256 x, uint256 y, uint256 d) internal pure returns (uint256 q) {
        (uint256 hi, uint256 lo) = Reference.mul512(x, y);
        (, q,) = Reference.div512(hi, lo, d);
    }

    function _expect(uint256 x, uint256 y, uint256 d, uint256 down, uint256 up) internal view {
        (bool ok, uint256 z) = _try(false, x, y, d);
        assertTrue(ok, "floor reverted");
        assertEq(z, down, "floor");
        (ok, z) = _try(true, x, y, d);
        assertTrue(ok, "ceil reverted");
        assertEq(z, up, "ceil");
    }

    function _expectFail(uint256 x, uint256 y, uint256 d) internal view {
        (bool ok,) = _try(false, x, y, d);
        assertFalse(ok, "floor should revert");
        (ok,) = _try(true, x, y, d);
        assertFalse(ok, "ceil should revert");
    }

    // ------------------------------------------------------------------ 512-bit compare helpers

    function _lt(uint256 ahi, uint256 alo, uint256 bhi, uint256 blo) internal pure returns (bool) {
        return ahi < bhi || (ahi == bhi && alo < blo);
    }

    function _le(uint256 ahi, uint256 alo, uint256 bhi, uint256 blo) internal pure returns (bool) {
        return ahi < bhi || (ahi == bhi && alo <= blo);
    }

    function _add(uint256 hi, uint256 lo, uint256 v) internal pure returns (uint256, uint256) {
        unchecked {
            uint256 nlo = lo + v;
            return (hi + (nlo < lo ? 1 : 0), nlo);
        }
    }
}
