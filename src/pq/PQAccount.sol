// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {MLDSA65} from "./MLDSA65.sol";

/// @notice A minimal smart account controlled only by an ML-DSA-65 key. There is no ECDSA owner,
///         so breaking elliptic curves does not give anyone control of it.
///
///         - `execute` runs a batch of calls. Anyone can submit it and pay the gas; only the
///           signature gives it authority.
///         - `isValidSignature` (ERC-1271) lets Permit2 accept this account's signatures, so
///           MiniSettler works with it unchanged.
///
///         A signature is the public key (1952 bytes) followed by the ML-DSA-65 signature (3309).
///         The account stores only a hash of the key, because storing 1952 bytes costs far more
///         than sending them.
///
///         Study code, not audited. Left out: key rotation and recovery (a lost key means lost
///         funds), ERC-4337, and a second signature scheme in case ML-DSA is broken.
contract PQAccount {
    struct Call {
        address target;
        uint256 value;
        bytes data;
    }

    bytes32 private constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 private constant NAME_HASH = keccak256("PQAccount");
    bytes32 private constant VERSION_HASH = keccak256("1");
    bytes32 private constant EXECUTE_TYPEHASH = keccak256("Execute(bytes32 callsHash,uint256 nonce,uint256 deadline)");
    bytes32 private constant MESSAGE_TYPEHASH = keccak256("Message(bytes32 hash)");

    /// @notice keccak256 of the ML-DSA-65 public key.
    bytes32 public immutable PUBLIC_KEY_HASH;

    /// @notice The nonce the next `execute` must be signed with.
    uint256 public nonce;

    error BadPublicKeyHash();
    error Expired(uint256 deadline);
    error InvalidSignature();

    constructor(bytes32 publicKeyHash) {
        if (publicKeyHash == bytes32(0)) revert BadPublicKeyHash();
        PUBLIC_KEY_HASH = publicKeyHash;
    }

    receive() external payable {}

    /// @notice Run `calls` in order. If one fails, all of them are undone and the nonce is not used.
    function execute(Call[] calldata calls, uint256 deadline, bytes calldata signature) external payable {
        if (block.timestamp > deadline) revert Expired(deadline);
        // The nonce is used up before any call runs, so a reentrant call cannot reuse the signature.
        if (!_verify(executeDigest(calls, nonce++, deadline), signature)) revert InvalidSignature();
        for (uint256 i; i < calls.length; ++i) {
            (bool ok, bytes memory ret) = calls[i].target.call{value: calls[i].value}(calls[i].data);
            if (!ok) {
                assembly ("memory-safe") {
                    revert(add(0x20, ret), mload(ret))
                }
            }
        }
    }

    /// @notice ERC-1271.
    function isValidSignature(bytes32 hash, bytes calldata signature) external view returns (bytes4) {
        return _verify(messageDigest(hash), signature) ? this.isValidSignature.selector : bytes4(0xffffffff);
    }

    /// @notice What the key signs to approve a batch.
    function executeDigest(Call[] calldata calls, uint256 nonce_, uint256 deadline) public view returns (bytes32) {
        return _digest(keccak256(abi.encode(EXECUTE_TYPEHASH, keccak256(abi.encode(calls)), nonce_, deadline)));
    }

    /// @notice What the key signs to approve `hash` for `isValidSignature`.
    /// @dev Never `hash` itself: a Permit2 hash does not name the owner, so one signature would work
    ///      for every account that shares this key. The separate type also stops a signature given
    ///      to an app from being used in `execute`.
    function messageDigest(bytes32 hash) public view returns (bytes32) {
        return _digest(keccak256(abi.encode(MESSAGE_TYPEHASH, hash)));
    }

    function _digest(bytes32 structHash) private view returns (bytes32) {
        bytes32 domain = keccak256(abi.encode(DOMAIN_TYPEHASH, NAME_HASH, VERSION_HASH, block.chainid, address(this)));
        return keccak256(abi.encodePacked("\x19\x01", domain, structHash));
    }

    function _verify(bytes32 digest, bytes calldata signature) private view returns (bool) {
        if (signature.length < MLDSA65.PUBLIC_KEY_LENGTH) return false;
        if (keccak256(signature[:MLDSA65.PUBLIC_KEY_LENGTH]) != PUBLIC_KEY_HASH) return false;
        return MLDSA65.verify(signature, digest);
    }
}
