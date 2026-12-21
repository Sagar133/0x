// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {MulDiv} from "src/math/MulDiv.sol";
import {MulDivHarness} from "./MulDiv.t.sol";

/// @notice Symbolic checks for Halmos (`check_*` functions; forge ignores them).
///         Arguments are symbolic: a passing check holds for *every* input, not a sample.
///
///         Run: halmos --match-contract MulDivSymbolicTest --test-parallel
///
///         Stating the whole spec in one query (x*y/d against a 512-bit reference) times out:
///         SMT solvers cannot handle 256-bit nonlinear multiplication and division at that size.
///         So mulDiv is proven by composition. Each algorithm step is a separate lemma, checked
///         for all 256-bit inputs against the library's own step functions. The algebra that
///         chains them is in the comment block before the lemmas.
contract MulDivSymbolicTest is Test {
    MulDivHarness h = new MulDivHarness();

    // ------------------------------------------------------------------ mulDivUp from mulDiv

    /// mulDivUp is mulDiv + 1 exactly when there is a remainder, and it reverts iff that does not
    /// fit. Proven for all inputs, relative to mulDiv, which is proven by the lemmas below.
    function check_mulDivUp(uint256 x, uint256 y, uint256 d) public view {
        bool floorOk;
        uint256 f;
        try h.mulDiv(x, y, d) returns (uint256 z) {
            (floorOk, f) = (true, z);
        } catch {}

        try h.mulDivUp(x, y, d) returns (uint256 c) {
            assert(floorOk);
            if (mulmod(x, y, d) == 0) {
                assert(c == f);
            } else {
                // Written as explicit asserts: a checked `f + 1` would panic inside the test on
                // overflow, and Halmos ignores panics other than assert, so that case was
                // silently skipped. Mutation testing found this.
                assert(f != type(uint256).max);
                unchecked {
                    assert(c == f + 1);
                }
            }
        } catch (bytes memory err) {
            assert(!floorOk || (f == type(uint256).max && mulmod(x, y, d) != 0));
            assert(keccak256(err) == keccak256(abi.encodeWithSelector(MulDiv.MulDivFailed.selector)));
        }
    }

    /// The rounding step on its own, for all z: z + 1 when rounding up, z otherwise, and a
    /// MulDivFailed revert exactly when z + 1 does not fit. check_mulDivUp above proves the same
    /// on correct code, but it times out on a broken version (finding x, y, d with floor
    /// == 2^256 - 1 and a remainder is a hard nonlinear search). This lemma has no
    /// multiplication, so a broken check gives an immediate counterexample.
    function check_roundUp(uint256 z, bool up) public view {
        try h.roundUp(z, up) returns (uint256 c) {
            assert(!(up && z == type(uint256).max));
            unchecked {
                assert(c == (up ? z + 1 : z));
            }
        } catch (bytes memory err) {
            assert(up && z == type(uint256).max);
            assert(keccak256(err) == keccak256(abi.encodeWithSelector(MulDiv.MulDivFailed.selector)));
        }
    }

    // ------------------------------------------------------------------ step lemmas
    //
    // Proof of mulDiv by composition. Each lemma below is checked for *all* 256-bit inputs
    // against the library's own step functions. The glue between them is ordinary algebra,
    // written out in the README:
    //   mul512: lo = P mod 2^256 and mm = P mod (2^256-1) by EVM semantics, so crtHigh gives
    //           hi = floor(P / 2^256)                                        [check_crtHigh]
    //   fits:   P / d < 2^256  <=>  hi < d                                     [algebra]
    //   step 2: r = P mod d (EVM mulmod), so [hi lo] - r = q*d exactly        [check_sub512]
    //   step 3: twos = 2^s, dOdd = d / twos is odd, lo' = low word of (q*d) / twos
    //           [check_lowestBit + check_shiftDown512_allShifts + check_divPow2_allShifts]
    //   step 4: dOdd * invOdd(dOdd) == 1 mod 2^256          [check_newtonSeed + check_newtonStep_*]
    //   step 5: (q*dOdd mod 2^256) * inv == q mod 2^256, and q < 2^256        [check_exactDivision]

    /// CRT recombination. Write P = hi*2^256 + lo. Since 2^256 == 1 mod (2^256-1), we get
    /// P mod (2^256-1) = (hi + lo) mod (2^256-1). crtHigh recovers hi from that and lo. The
    /// precondition P <= (2^256-1)^2 means hi <= 2^256-2, and lo <= 1 when hi == 2^256-2.
    function check_crtHigh(uint256 hi, uint256 lo) public pure {
        uint256 max = type(uint256).max;
        vm.assume(hi < max - 1 || (hi == max - 1 && lo <= 1));
        uint256 mm = addmod(hi, lo, max);
        assert(MulDiv.crtHigh(mm, lo) == hi);
    }

    /// 512-bit subtraction with borrow: adding r back gives the original value.
    function check_sub512(uint256 hi, uint256 lo, uint256 r) public pure {
        vm.assume(hi > 0 || lo >= r); // r <= [hi lo]
        (uint256 h2, uint256 l2) = MulDiv.sub512(hi, lo, r);
        unchecked {
            uint256 l3 = l2 + r;
            uint256 h3 = h2 + (l3 < l2 ? 1 : 0);
            assert(h3 == hi && l3 == lo);
        }
    }

    /// Step 3a: lowestBit(d) is 2^s for d = odd * 2^s.
    function check_lowestBit(uint256 dOdd, uint8 s) public pure {
        dOdd |= 1;
        assert(MulDiv.lowestBit(dOdd << s) == uint256(1) << s);
    }

    /// Step 3b, for every shift s: when 2^s divides lo, shiftDown512(hi, lo, 2^s) is the low word
    /// of [hi lo] >> s. With s symbolic the solver times out (division by an unknown), so s
    /// is enumerated. Each iteration is its own query, and `or` is computed without branching so
    /// paths do not multiply.
    function check_shiftDown512_allShifts(uint256 hi, uint256 lo) public pure {
        assert(MulDiv.shiftDown512(hi, lo, 1) == lo); // s = 0
        for (uint256 s = 1; s < 256; ++s) {
            uint256 twos = uint256(1) << s;
            bool precondFails = lo & (twos - 1) != 0;
            bool correct = MulDiv.shiftDown512(hi, lo, twos) == ((lo >> s) | (hi << (256 - s)));
            bool ok;
            assembly {
                ok := or(precondFails, correct)
            }
            assert(ok);
        }
    }

    /// Step 3c, for every shift s: (odd * 2^s) / 2^s == odd (when nothing was shifted out).
    function check_divPow2_allShifts(uint256 dOdd) public pure {
        dOdd |= 1;
        for (uint256 s; s < 256; ++s) {
            uint256 d = dOdd << s;
            bool precondFails = d >> s != dOdd;
            bool correct = MulDiv.div256(d, uint256(1) << s) == dOdd;
            bool ok;
            assembly {
                ok := or(precondFails, correct)
            }
            assert(ok);
        }
    }

    /// The 4-bit seed: (3d) xor 2 is an inverse of odd d mod 16.
    function check_newtonSeed(uint256 d) public pure {
        d |= 1;
        unchecked {
            assert((d * MulDiv.newtonSeed(d)) & 0xf == 1);
        }
    }

    /// Newton step: if d * inv == 1 mod 2^k, then d * next == 1 mod 2^(2k).
    /// Algebra: d*inv = 1 + e with 2^k | e, so d*next = (1 + e)(1 - e) = 1 - e^2 and 2^(2k) | e^2.
    function _newtonStep(uint256 d, uint256 inv, uint256 k) internal pure {
        uint256 maskK = (uint256(1) << k) - 1;
        uint256 mask2K = 2 * k >= 256 ? type(uint256).max : (uint256(1) << (2 * k)) - 1;
        unchecked {
            vm.assume((d * inv) & maskK == 1);
            assert((d * MulDiv.newtonStep(d, inv)) & mask2K == 1);
        }
    }

    function check_newtonStep_4(uint256 d, uint256 inv) public pure {
        _newtonStep(d, inv, 4);
    }

    function check_newtonStep_8(uint256 d, uint256 inv) public pure {
        _newtonStep(d, inv, 8);
    }

    function check_newtonStep_16(uint256 d, uint256 inv) public pure {
        _newtonStep(d, inv, 16);
    }

    function check_newtonStep_32(uint256 d, uint256 inv) public pure {
        _newtonStep(d, inv, 32);
    }

    function check_newtonStep_64(uint256 d, uint256 inv) public pure {
        _newtonStep(d, inv, 64);
    }

    function check_newtonStep_128(uint256 d, uint256 inv) public pure {
        _newtonStep(d, inv, 128);
    }

    /// Exact division: if d * inv == 1 mod 2^256, then (q*d mod 2^256) * inv == q mod 2^256.
    function check_exactDivision(uint256 q, uint256 d, uint256 inv) public pure {
        unchecked {
            vm.assume(d * inv == 1);
            assert((q * d) * inv == q);
        }
    }
}
