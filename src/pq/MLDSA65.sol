// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @notice ML-DSA-65 (FIPS 204) signature checks through X Layer's precompile.
///
///         Input:  public key (1952) || signature (3309) || message
///         Output: one word, 1 if the signature is valid and 0 if it is not
library MLDSA65 {
    /// @dev X Layer only. The address spells "xlayer", then 0x0100.
    address internal constant PRECOMPILE = 0x786C617965720000000000000000000000000100;
    uint256 internal constant PUBLIC_KEY_LENGTH = 1952;
    uint256 internal constant SIGNATURE_LENGTH = 3309;

    /// @param keyAndSignature The public key followed by the signature.
    function verify(bytes calldata keyAndSignature, bytes32 message) internal view returns (bool) {
        if (keyAndSignature.length != PUBLIC_KEY_LENGTH + SIGNATURE_LENGTH) return false;
        (bool ok, bytes memory ret) = PRECOMPILE.staticcall(abi.encodePacked(keyAndSignature, message));
        // On a chain without the precompile the call succeeds and returns nothing. That must
        // count as invalid, or every signature would pass there.
        return ok && ret.length == 32 && abi.decode(ret, (uint256)) == 1;
    }
}
