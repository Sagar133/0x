// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test, Vm} from "forge-std/Test.sol";
import {IERC20} from "forge-std/interfaces/IERC20.sol";

import {MiniSettler} from "src/MiniSettler.sol";
import {IMiniSettlerActions} from "src/IMiniSettlerActions.sol";
import {ISignatureTransfer, PERMIT2} from "src/interfaces/ISignatureTransfer.sol";
import {MLDSA65} from "src/pq/MLDSA65.sol";
import {PQAccount} from "src/pq/PQAccount.sol";

/// @dev Forge's EVM does not have X Layer's precompile. This stands in for it by asking a real
///      X Layer node, so the signature check itself is the live one.
contract PrecompileOverRpc {
    Vm private constant VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    fallback(bytes calldata input) external returns (bytes memory) {
        string memory params = string.concat(
            '[{"to":"', VM.toString(MLDSA65.PRECOMPILE), '","data":"', VM.toString(input), '"},"latest"]'
        );
        return VM.rpc("https://rpc.xlayer.tech", "eth_call", params);
    }
}

/// @notice Swaps signed with ML-DSA-65 only, on a fork of X Layer mainnet: the real Permit2, the
///         real Uniswap V3 USDT0/WOKB pool and the real precompile (see PrecompileOverRpc).
///         test/oracle/mldsa65.py makes the signatures.
contract PQAccountXLayerTest is Test {
    IERC20 constant USDT0 = IERC20(0x779Ded0c9e1022225f8E0630b35a9b54bE713736);
    IERC20 constant WOKB = IERC20(0xe538905cf8410324e03A5A23C1c177a474D59b2b);
    uint256 constant SELL = 100e6; // 100 USDT0
    bytes32 constant SEED = keccak256("mini-settler test seed");

    MiniSettler settler;
    PQAccount account;
    address recipient = makeAddr("recipient");
    address relayer = makeAddr("relayer");
    uint256 deadline;

    function setUp() public {
        vm.createSelectFork("https://rpc.xlayer.tech");
        vm.etch(MLDSA65.PRECOMPILE, type(PrecompileOverRpc).runtimeCode);
        vm.allowCheatcodes(MLDSA65.PRECOMPILE);
        settler = new MiniSettler(
            0x4B2ab38DBF28D31D467aA8993f6c2585981D6804,
            0xe34f199b19b2b4f47f68442619d555527d244f78a3297ea89325f843f87b8b54
        );
        account = new PQAccount(keccak256(_python("pk", SEED, "")));
        deal(address(USDT0), address(account), SELL);
        deadline = block.timestamp + 1 hours;
    }

    // ---------------------------------------------------------------- helpers

    function _python(string memory command, bytes32 seed, bytes memory message) internal returns (bytes memory) {
        string[] memory cmd = new string[](message.length == 0 ? 4 : 5);
        cmd[0] = "python3";
        cmd[1] = "test/oracle/mldsa65.py";
        cmd[2] = command;
        cmd[3] = vm.toString(seed);
        if (message.length != 0) cmd[4] = vm.toString(message);
        return vm.ffi(cmd);
    }

    function _sign(bytes32 digest) internal returns (bytes memory) {
        return _python("sign", SEED, abi.encode(digest));
    }

    function _path() internal pure returns (bytes memory) {
        return abi.encodePacked(USDT0, uint24(500), WOKB);
    }

    /// Send the tokens to the settler and swap them, in one batch. No permit and no approval.
    function _transferAndSwap() internal view returns (PQAccount.Call[] memory calls) {
        bytes[] memory actions = new bytes[](1);
        actions[0] = abi.encodeCall(IMiniSettlerActions.UNISWAPV3, (address(settler), 10_000, _path(), 0));
        calls = new PQAccount.Call[](2);
        calls[0] = PQAccount.Call(address(USDT0), 0, abi.encodeCall(IERC20.transfer, (address(settler), SELL)));
        calls[1] = PQAccount.Call(
            address(settler),
            0,
            abi.encodeCall(MiniSettler.execute, (MiniSettler.Slippage(recipient, WOKB, 1), actions))
        );
    }

    function _permitHash(ISignatureTransfer.PermitTransferFrom memory p) internal view returns (bytes32) {
        bytes32 permitted = keccak256(
            abi.encode(
                keccak256("TokenPermissions(address token,uint256 amount)"), p.permitted.token, p.permitted.amount
            )
        );
        bytes32 typehash = keccak256(
            "PermitTransferFrom(TokenPermissions permitted,address spender,uint256 nonce,uint256 deadline)TokenPermissions(address token,uint256 amount)"
        );
        return keccak256(
            abi.encodePacked(
                "\x19\x01",
                PERMIT2.DOMAIN_SEPARATOR(),
                keccak256(abi.encode(typehash, permitted, address(settler), p.nonce, p.deadline))
            )
        );
    }

    // ---------------------------------------------------------------- swaps

    function test_swap_oneSignature() public {
        PQAccount.Call[] memory calls = _transferAndSwap();
        bytes memory sig = _sign(account.executeDigest(calls, 0, deadline));

        vm.prank(relayer);
        account.execute(calls, deadline, sig);

        assertGt(WOKB.balanceOf(recipient), 0, "no output");
        assertEq(USDT0.balanceOf(address(account)), 0, "USDT0 not spent");
        assertEq(USDT0.balanceOf(address(settler)), 0, "settler kept USDT0");
        assertEq(WOKB.balanceOf(address(settler)), 0, "settler kept WOKB");
        assertEq(account.nonce(), 1);
    }

    /// The path an ordinary wallet uses. Permit2 checks the ML-DSA signature through ERC-1271.
    function test_swap_throughPermit2() public {
        ISignatureTransfer.PermitTransferFrom memory p = ISignatureTransfer.PermitTransferFrom({
            permitted: ISignatureTransfer.TokenPermissions(address(USDT0), SELL), nonce: 0, deadline: deadline
        });
        bytes[] memory actions = new bytes[](1);
        actions[0] = abi.encodeCall(
            IMiniSettlerActions.UNISWAPV3_VIP, (recipient, p, _path(), _sign(account.messageDigest(_permitHash(p))), 1)
        );
        PQAccount.Call[] memory calls = new PQAccount.Call[](2);
        calls[0] = PQAccount.Call(address(USDT0), 0, abi.encodeCall(IERC20.approve, (address(PERMIT2), SELL)));
        calls[1] = PQAccount.Call(
            address(settler),
            0,
            abi.encodeCall(MiniSettler.execute, (MiniSettler.Slippage(address(0), IERC20(address(0)), 0), actions))
        );
        bytes memory sig = _sign(account.executeDigest(calls, 0, deadline));

        vm.prank(relayer);
        account.execute(calls, deadline, sig);

        assertGt(WOKB.balanceOf(recipient), 0, "no output");
        assertEq(USDT0.balanceOf(address(account)), 0, "USDT0 not spent");
    }

    // ---------------------------------------------------------------- attacks

    function test_attack_replayedBatch() public {
        PQAccount.Call[] memory calls = _transferAndSwap();
        bytes memory sig = _sign(account.executeDigest(calls, 0, deadline));
        account.execute(calls, deadline, sig);
        deal(address(USDT0), address(account), SELL);

        vm.expectRevert(PQAccount.InvalidSignature.selector);
        account.execute(calls, deadline, sig);
    }

    function test_attack_changedBatch() public {
        PQAccount.Call[] memory calls = _transferAndSwap();
        bytes memory sig = _sign(account.executeDigest(calls, 0, deadline));
        calls[0].data = abi.encodeCall(IERC20.transfer, (relayer, SELL));

        vm.expectRevert(PQAccount.InvalidSignature.selector);
        account.execute(calls, deadline, sig);
    }

    /// A valid signature by another key. The precompile accepts it, so only the key hash stops it.
    function test_attack_otherKey() public {
        PQAccount.Call[] memory calls = _transferAndSwap();
        bytes32 digest = account.executeDigest(calls, 0, deadline);
        bytes memory sig = _python("sign", keccak256("attacker seed"), abi.encode(digest));
        (, bytes memory ret) = MLDSA65.PRECOMPILE.staticcall(abi.encodePacked(sig, digest));
        assertEq(abi.decode(ret, (uint256)), 1, "the attacker's signature should be genuine");

        vm.expectRevert(PQAccount.InvalidSignature.selector);
        account.execute(calls, deadline, sig);
    }

    /// Two accounts with one key: a signature for the first must not work on the second.
    function test_attack_sameKeyOtherAccount() public {
        PQAccount second = new PQAccount(account.PUBLIC_KEY_HASH());
        bytes32 hash = keccak256("a permit hash");
        bytes memory sig = _sign(account.messageDigest(hash));
        assertEq(account.isValidSignature(hash, sig), bytes4(0x1626ba7e));
        assertEq(second.isValidSignature(hash, sig), bytes4(0xffffffff));
    }

    /// An app asks for a signature on a hash that is really the inner hash of a batch. Without a
    /// separate type for messages, that signature would run the batch.
    function test_attack_messageUsedAsBatch() public {
        PQAccount.Call[] memory calls = _transferAndSwap();
        bytes32 batch = keccak256(
            abi.encode(
                keccak256("Execute(bytes32 callsHash,uint256 nonce,uint256 deadline)"),
                keccak256(abi.encode(calls)),
                uint256(0),
                deadline
            )
        );
        bytes memory sig = _sign(account.messageDigest(batch));
        assertEq(account.isValidSignature(batch, sig), bytes4(0x1626ba7e));

        vm.expectRevert(PQAccount.InvalidSignature.selector);
        account.execute(calls, deadline, sig);
    }

    /// On a chain without the precompile, the call to it succeeds and returns nothing.
    function test_attack_noPrecompile() public {
        PQAccount.Call[] memory calls = _transferAndSwap();
        bytes memory sig = _sign(account.executeDigest(calls, 0, deadline));
        vm.etch(MLDSA65.PRECOMPILE, "");

        vm.expectRevert(PQAccount.InvalidSignature.selector);
        account.execute(calls, deadline, sig);
    }

    // ---------------------------------------------------------------- input checks

    function test_revert_badSignature() public {
        PQAccount.Call[] memory calls = _transferAndSwap();
        bytes memory sig = _sign(account.executeDigest(calls, 0, deadline));

        bytes memory flipped = bytes.concat(sig);
        flipped[1952 + 100] ^= 0x01;
        vm.expectRevert(PQAccount.InvalidSignature.selector);
        account.execute(calls, deadline, flipped);

        vm.expectRevert(PQAccount.InvalidSignature.selector);
        account.execute(calls, deadline, "");

        vm.expectRevert(PQAccount.InvalidSignature.selector);
        account.execute(calls, deadline, bytes.concat(sig, hex"00"));
    }

    function test_revert_expired() public {
        PQAccount.Call[] memory calls = _transferAndSwap();
        bytes memory sig = _sign(account.executeDigest(calls, 0, deadline));
        vm.warp(deadline + 1);

        vm.expectRevert(abi.encodeWithSelector(PQAccount.Expired.selector, deadline));
        account.execute(calls, deadline, sig);
    }

    /// A failed call undoes the batch, and the same signature still works afterwards.
    function test_failedCallUndoesBatch() public {
        PQAccount.Call[] memory calls = _transferAndSwap();
        bytes memory sig = _sign(account.executeDigest(calls, 0, deadline));
        deal(address(USDT0), address(account), SELL - 1);
        vm.expectRevert();
        account.execute(calls, deadline, sig);
        assertEq(account.nonce(), 0);

        deal(address(USDT0), address(account), SELL);
        account.execute(calls, deadline, sig);
        assertGt(WOKB.balanceOf(recipient), 0);
    }
}
