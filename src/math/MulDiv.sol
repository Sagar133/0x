// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @title MulDiv
/// @notice Full-precision `x * y / d` for uint256 with explicit rounding direction.
///
///         `x * y` can be as large as 2^512, so it does not fit in a word. We compute the 512-bit
///         product exactly, divide it by `d` exactly, and revert only when the *quotient*
///         does not fit in 256 bits. Plain `x * y / d` reverts as soon as `x * y` overflows,
///         even when the true result is small.
///
///         Rounding: `mulDiv` rounds down (toward zero) and `mulDivUp` rounds up. Use the
///         direction that favors the protocol. Round down what the protocol pays out and round
///         up what it charges, so that rounding error can never be turned into a profit.
///
///         Algorithm (after Remco Bloemen, "Mathemagic: full multiply" and "512-bit division"):
///         1. 512-bit product via the Chinese Remainder Theorem: `lo = x*y mod 2^256` and
///            `mm = x*y mod (2^256 - 1)` determine `hi = mm - lo - (mm < lo)`.
///         2. Subtract `r = x*y mod d` so the 512-bit value is an exact multiple of `d`.
///         3. Divide out the largest power of two from `d` (and the product). `d` becomes odd,
///            so it has an inverse mod 2^256.
///         4. Invert odd `d` mod 2^256 with Newton–Raphson. `inv = (3*d) ^ 2` is correct to 4
///            bits (a known identity for odd d), and each step `inv *= 2 - d*inv` doubles the
///            correct bits: 4 → 8 → 16 → 32 → 64 → 128 → 256 (6 steps).
///         5. Because the remaining value is an exact multiple of `d`, the quotient equals the
///            low word times `inv`, mod 2^256. The high word has been folded into the low word
///            during step 3.
library MulDiv {
    /// @notice Thrown for `d == 0`, or when the rounded result is `>= 2^256`.
    error MulDivFailed();

    /// @notice The full 512-bit product `x * y = hi * 2^256 + lo`.
    function mul512(uint256 x, uint256 y) internal pure returns (uint256 hi, uint256 lo) {
        uint256 mm;
        assembly ("memory-safe") {
            mm := mulmod(x, y, not(0x00))
            lo := mul(x, y)
        }
        hi = crtHigh(mm, lo);
    }

    /// @notice floor(x * y / d). Reverts if `d == 0` or the result overflows uint256.
    function mulDiv(uint256 x, uint256 y, uint256 d) internal pure returns (uint256 z) {
        (uint256 hi, uint256 lo) = mul512(x, y);

        // Fast path: the product fits in 256 bits. Only `d == 0` can fail.
        if (hi == 0) {
            if (d == 0) _fail();
            assembly ("memory-safe") {
                z := div(lo, d)
            }
            return z;
        }

        // The quotient fits in 256 bits iff x*y < d * 2^256 iff hi < d. This also rejects d == 0.
        if (d <= hi) _fail();

        uint256 r;
        assembly ("memory-safe") {
            r := mulmod(x, y, d)
        }
        (hi, lo) = sub512(hi, lo, r); // now [hi lo] is an exact multiple of d
        (lo, d) = divTwos(hi, lo, d); // d is now odd and lo = low word of [hi lo] / twos
        unchecked {
            z = lo * invOdd(d); // exact division = multiplication by the inverse
        }
    }

    // -----------------------------------------------------------------------------------------
    // Algorithm steps. Each one is proven separately in test/math/MulDiv.halmos.t.sol. They are
    // `internal` so the proofs run against this exact code. The compiler inlines them.
    // -----------------------------------------------------------------------------------------

    /// @dev Step 1 (CRT recombination): given lo = P mod 2^256 and mm = P mod (2^256 - 1) for
    ///      some P <= (2^256 - 1)^2, returns hi = floor(P / 2^256).
    function crtHigh(uint256 mm, uint256 lo) internal pure returns (uint256 hi) {
        assembly ("memory-safe") {
            hi := sub(sub(mm, lo), lt(mm, lo))
        }
    }

    /// @dev Step 2: [hi lo] - r as a 512-bit subtraction (requires r <= [hi lo]).
    function sub512(uint256 hi, uint256 lo, uint256 r) internal pure returns (uint256 hiOut, uint256 loOut) {
        assembly ("memory-safe") {
            hiOut := sub(hi, gt(r, lo))
            loOut := sub(lo, r)
        }
    }

    /// @dev Step 3: let twos = largest power of two dividing d (d != 0). Returns d / twos (odd),
    ///      and the low word of [hi lo] / twos (requires twos | lo).
    function divTwos(uint256 hi, uint256 lo, uint256 d) internal pure returns (uint256 loOut, uint256 dOdd) {
        uint256 twos = lowestBit(d);
        (loOut, dOdd) = (shiftDown512(hi, lo, twos), div256(d, twos));
    }

    /// @dev Step 3a: the lowest set bit of d, i.e. 2^s where d = odd * 2^s.
    function lowestBit(uint256 d) internal pure returns (uint256 twos) {
        assembly ("memory-safe") {
            twos := and(d, sub(0x00, d))
        }
    }

    /// @dev Step 3b: for twos = 2^s, the low word of [hi lo] >> s (requires twos | lo).
    ///      Computes hi * (2^256 / twos) as hi * ((2^256 - twos) / twos + 1) to stay in 256 bits.
    function shiftDown512(uint256 hi, uint256 lo, uint256 twos) internal pure returns (uint256 loOut) {
        assembly ("memory-safe") {
            loOut := or(div(lo, twos), mul(hi, add(div(sub(0x00, twos), twos), 0x01)))
        }
    }

    /// @dev Plain EVM division (floor; 0 when b == 0). Separate so the proofs can target it.
    function div256(uint256 a, uint256 b) internal pure returns (uint256 c) {
        assembly ("memory-safe") {
            c := div(a, b)
        }
    }

    /// @dev Step 4: inverse of odd d mod 2^256, as a 4-bit seed then 6 Newton steps.
    function invOdd(uint256 d) internal pure returns (uint256 inv) {
        inv = newtonSeed(d); // correct to 4 bits
        inv = newtonStep(d, inv); // 8
        inv = newtonStep(d, inv); // 16
        inv = newtonStep(d, inv); // 32
        inv = newtonStep(d, inv); // 64
        inv = newtonStep(d, inv); // 128
        inv = newtonStep(d, inv); // 256
    }

    /// @dev (3d) xor 2 is an inverse of odd d mod 2^4.
    function newtonSeed(uint256 d) internal pure returns (uint256 inv) {
        assembly ("memory-safe") {
            inv := xor(mul(0x03, d), 0x02)
        }
    }

    /// @dev If d * inv == 1 mod 2^k, the result is an inverse mod 2^(2k).
    function newtonStep(uint256 d, uint256 inv) internal pure returns (uint256 next) {
        assembly ("memory-safe") {
            next := mul(inv, sub(0x02, mul(d, inv)))
        }
    }

    function _fail() private pure {
        assembly ("memory-safe") {
            mstore(0x00, 0xad251c27) // `MulDivFailed()`
            revert(0x1c, 0x04)
        }
    }

    /// @notice ceil(x * y / d). Reverts if `d == 0` or the result overflows uint256.
    function mulDivUp(uint256 x, uint256 y, uint256 d) internal pure returns (uint256 z) {
        z = mulDiv(x, y, d); // reverts on d == 0, so the mulmod below is safe
        bool hasRemainder;
        assembly ("memory-safe") {
            hasRemainder := iszero(iszero(mulmod(x, y, d)))
        }
        z = roundUp(z, hasRemainder);
    }

    /// @dev z + 1 if `up`, else z. Reverts if that does not fit, i.e. floor was 2^256 - 1 and
    ///      there is a remainder. Separate so the proofs can target it.
    function roundUp(uint256 z, bool up) internal pure returns (uint256) {
        if (up) {
            if (z == type(uint256).max) _fail();
            unchecked {
                ++z;
            }
        }
        return z;
    }
}
