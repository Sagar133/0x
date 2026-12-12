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
        assembly ("memory-safe") {
            let mm := mulmod(x, y, not(0x00))
            lo := mul(x, y)
            hi := sub(sub(mm, lo), lt(mm, lo))
        }
    }

    /// @notice floor(x * y / d). Reverts if `d == 0` or the result overflows uint256.
    function mulDiv(uint256 x, uint256 y, uint256 d) internal pure returns (uint256 z) {
        assembly ("memory-safe") {
            let mm := mulmod(x, y, not(0x00))
            let lo := mul(x, y)
            let hi := sub(sub(mm, lo), lt(mm, lo))

            // Fast path: product fits in 256 bits. Only `d == 0` can fail.
            if iszero(hi) {
                if iszero(d) {
                    mstore(0x00, 0xad251c27) // `MulDivFailed()`
                    revert(0x1c, 0x04)
                }
                z := div(lo, d)
            }
            if hi {
                // The quotient fits in 256 bits iff hi < d. This also rejects d == 0.
                if iszero(gt(d, hi)) {
                    mstore(0x00, 0xad251c27) // `MulDivFailed()`
                    revert(0x1c, 0x04)
                }

                // Step 2: make [hi lo] divisible by d.
                let r := mulmod(x, y, d)
                hi := sub(hi, gt(r, lo))
                lo := sub(lo, r)

                // Step 3: factor out powers of two. `twos` is the largest power of two
                // dividing d (lowest set bit). This is always >= 1 because d != 0.
                let twos := and(d, sub(0x00, d))
                d := div(d, twos)
                lo := div(lo, twos)
                // Shift hi's bits into lo: multiply hi by 2^256 / twos. We compute that as
                // (2^256 - twos) / twos + 1 to stay in 256-bit arithmetic.
                lo := or(lo, mul(hi, add(div(sub(0x00, twos), twos), 0x01)))

                // Step 4: inverse of odd d mod 2^256.
                let inv := xor(mul(0x03, d), 0x02) // correct to 4 bits
                inv := mul(inv, sub(0x02, mul(d, inv))) // 8
                inv := mul(inv, sub(0x02, mul(d, inv))) // 16
                inv := mul(inv, sub(0x02, mul(d, inv))) // 32
                inv := mul(inv, sub(0x02, mul(d, inv))) // 64
                inv := mul(inv, sub(0x02, mul(d, inv))) // 128
                inv := mul(inv, sub(0x02, mul(d, inv))) // 256

                // Step 5: exact division as multiplication by the inverse.
                z := mul(lo, inv)
            }
        }
    }

    /// @notice ceil(x * y / d). Reverts if `d == 0` or the result overflows uint256.
    function mulDivUp(uint256 x, uint256 y, uint256 d) internal pure returns (uint256 z) {
        z = mulDiv(x, y, d); // reverts on d == 0, so the mulmod below is safe
        assembly ("memory-safe") {
            if mulmod(x, y, d) {
                z := add(0x01, z)
                // floor was 2^256 - 1 and there is a remainder: the ceiling does not fit.
                if iszero(z) {
                    mstore(0x00, 0xad251c27) // `MulDivFailed()`
                    revert(0x1c, 0x04)
                }
            }
        }
    }
}
