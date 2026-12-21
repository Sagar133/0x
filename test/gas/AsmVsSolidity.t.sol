// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {SafeTransfer} from "src/lib/SafeTransfer.sol";
import {TestToken} from "src/testnet/TestToken.sol";

/// @notice Each technique MiniSettler (and 0x Settler) writes in assembly, next to the plain
///         Solidity you would write otherwise. Each `bench*` function measures only the
///         operation itself with gasleft(), so call overhead is not counted.
///
///         Every pair is also checked to return the same result: a faster version that is
///         wrong is not an optimization.
contract Variants {
    using SafeTransfer for IERC20;

    // ------------------------------------------------------------ 1. parse a path hop

    function hopAsm(bytes calldata path, uint256 h)
        external
        view
        returns (uint256 gasUsed, address a, uint24 f, address b)
    {
        bytes memory p = path;
        uint256 g = gasleft();
        assembly ("memory-safe") {
            let ptr := add(add(0x20, p), mul(h, 23))
            a := shr(0x60, mload(ptr))
            f := shr(0xe8, mload(add(0x14, ptr)))
            b := shr(0x60, mload(add(0x17, ptr)))
        }
        gasUsed = g - gasleft();
    }

    function hopSol(bytes calldata path, uint256 h)
        external
        view
        returns (uint256 gasUsed, address a, uint24 f, address b)
    {
        bytes memory p = path;
        uint256 g = gasleft();
        uint256 o = h * 23;
        uint160 x;
        for (uint256 i; i < 20; ++i) x = (x << 8) | uint8(p[o + i]);
        a = address(x);
        uint24 fee;
        for (uint256 i; i < 3; ++i) fee = (fee << 8) | uint8(p[o + 20 + i]);
        f = fee;
        uint160 y;
        for (uint256 i; i < 20; ++i) y = (y << 8) | uint8(p[o + 23 + i]);
        b = address(y);
        gasUsed = g - gasleft();
    }

    /// Idiomatic Solidity: calldata slices. Only possible while the path is still calldata;
    /// MiniSettler decodes it to memory first, which is why it uses assembly.
    function hopSlice(bytes calldata p, uint256 h)
        external
        view
        returns (uint256 gasUsed, address a, uint24 f, address b)
    {
        uint256 g = gasleft();
        uint256 o = h * 23;
        a = address(bytes20(p[o:o + 20]));
        f = uint24(bytes3(p[o + 20:o + 23]));
        b = address(bytes20(p[o + 23:o + 43]));
        gasUsed = g - gasleft();
    }

    // ------------------------------------------------------------ 2. CREATE2 pool address

    address constant FACTORY = 0x1F98431c8aD98523631AE4a59f267346ea31F984;
    bytes32 constant INIT_HASH = 0xe34f199b19b2b4f47f68442619d555527d244f78a3297ea89325f843f87b8b54;

    function poolAsm(address t0, address t1, uint24 fee) external view returns (uint256 gasUsed, address pool) {
        uint256 g = gasleft();
        // Hash in scratch memory instead of building `bytes` with abi.encode/encodePacked.
        assembly ("memory-safe") {
            let m := mload(0x40)
            mstore(m, t0)
            mstore(add(m, 0x20), t1)
            mstore(add(m, 0x40), fee)
            let salt := keccak256(m, 0x60)
            mstore(m, or(shl(0xa0, 0xff), FACTORY)) // 0xff ++ factory, right-aligned in 21 bytes
            mstore(add(m, 0x20), salt)
            mstore(add(m, 0x40), INIT_HASH)
            pool := and(keccak256(add(m, 0x0b), 0x55), 0xffffffffffffffffffffffffffffffffffffffff)
        }
        gasUsed = g - gasleft();
    }

    function poolSol(address t0, address t1, uint24 fee) external view returns (uint256 gasUsed, address pool) {
        uint256 g = gasleft();
        bytes32 salt = keccak256(abi.encode(t0, t1, fee));
        pool = address(uint160(uint256(keccak256(abi.encodePacked(hex"ff", FACTORY, salt, INIT_HASH)))));
        gasUsed = g - gasleft();
    }

    // ------------------------------------------------------------ 3. write the amount into calldata (BASIC)

    function spliceAsm(bytes calldata data, uint256 offset, uint256 amount)
        external
        view
        returns (uint256 gasUsed, bytes memory out)
    {
        out = data;
        uint256 g = gasleft();
        if (offset + 32 > out.length) revert();
        assembly ("memory-safe") {
            mstore(add(add(out, 0x20), offset), amount)
        }
        gasUsed = g - gasleft();
    }

    function spliceSol(bytes calldata data, uint256 offset, uint256 amount)
        external
        view
        returns (uint256 gasUsed, bytes memory out)
    {
        out = data;
        uint256 g = gasleft();
        bytes32 v = bytes32(amount);
        for (uint256 i; i < 32; ++i) out[offset + i] = v[i];
        gasUsed = g - gasleft();
    }

    // ------------------------------------------------------------ 4. branchless select (0x's Ternary.sol)

    function ternaryAsm(bool c, uint256 x, uint256 y) external view returns (uint256 gasUsed, uint256 r) {
        uint256 g = gasleft();
        assembly ("memory-safe") {
            r := xor(x, mul(xor(x, y), iszero(c)))
        }
        gasUsed = g - gasleft();
    }

    function ternarySol(bool c, uint256 x, uint256 y) external view returns (uint256 gasUsed, uint256 r) {
        uint256 g = gasleft();
        r = c ? x : y;
        gasUsed = g - gasleft();
    }

    // ------------------------------------------------------------ 5. ERC-20 transfer that tolerates USDT

    function transferAsm(address token, address to, uint256 amount) external returns (uint256 gasUsed) {
        uint256 g = gasleft();
        // Solady-style: build calldata in scratch space, accept `true` or (no data + has code).
        assembly ("memory-safe") {
            mstore(0x14, to)
            mstore(0x34, amount)
            mstore(0x00, 0xa9059cbb000000000000000000000000)
            let ok := call(gas(), token, 0, 0x10, 0x44, 0x00, 0x20)
            if iszero(and(eq(mload(0x00), 1), ok)) {
                if iszero(lt(or(iszero(extcodesize(token)), returndatasize()), ok)) {
                    mstore(0x00, 0x90b8ec18) // TransferFailed()
                    revert(0x1c, 0x04)
                }
            }
            mstore(0x34, 0) // restore the zero slot / free memory pointer's upper bytes
        }
        gasUsed = g - gasleft();
    }

    function transferSol(address token, address to, uint256 amount) external returns (uint256 gasUsed) {
        uint256 g = gasleft();
        IERC20(token).safeTransfer(to, amount); // src/lib/SafeTransfer.sol: abi.encodeCall + abi.decode
        gasUsed = g - gasleft();
    }

    // ------------------------------------------------------------ 6. bubble up a revert

    function bubbleAsm(address target) external returns (uint256 gasUsed) {
        uint256 g = gasleft();
        (bool ok, bytes memory ret) = target.call("");
        if (!ok) {
            gasUsed = g - gasleft();
            assembly ("memory-safe") {
                revert(add(ret, 0x20), mload(ret)) // the callee's exact error, unchanged
            }
        }
    }

    error CallFailed(bytes reason);

    function bubbleSol(address target) external returns (uint256 gasUsed) {
        uint256 g = gasleft();
        (bool ok, bytes memory ret) = target.call("");
        if (!ok) {
            gasUsed = g - gasleft();
            revert CallFailed(ret); // re-encodes and wraps it: callers see CallFailed, not the original
        }
    }

    // ------------------------------------------------------------ 7. one-transaction guard slot

    address transient tGuard;
    address sGuard;

    function noop() external {}

    // Measured around the guard only: the external call in the middle (what a guard protects)
    // is subtracted out, so only the slot reads/writes are counted.
    function guardTransient() external returns (uint256 gasUsed) {
        uint256 g = gasleft();
        if (tGuard != address(0)) revert();
        tGuard = msg.sender;
        uint256 c = gasleft();
        this.noop();
        c -= gasleft();
        tGuard = address(0);
        gasUsed = g - gasleft() - c;
    }

    function guardStorage() external returns (uint256 gasUsed) {
        uint256 g = gasleft();
        if (sGuard != address(0)) revert();
        sGuard = msg.sender;
        uint256 c = gasleft();
        this.noop();
        c -= gasleft();
        sGuard = address(0);
        gasUsed = g - gasleft() - c;
    }
}

contract Reverter {
    error Custom(uint256 a, address b);

    fallback() external {
        revert Custom(42, address(this));
    }
}

contract AsmVsSolidityTest is Test {
    Variants v;
    TestToken token;
    Reverter rev;
    string constant J = "micro";

    function setUp() public {
        v = new Variants();
        token = new TestToken("T", "T", 0, 1_000_000 ether);
        token.transfer(address(v), 1_000 ether);
        rev = new Reverter();
    }

    function _row(string memory key, uint256 asmGas, uint256 solGas) internal {
        _row(key, asmGas, solGas, 0);
    }

    function _row(string memory key, uint256 asmGas, uint256 solGas, uint256 idiomaticGas) internal {
        string memory r = key;
        if (idiomaticGas != 0) vm.serializeUint(r, "solidityCalldataSlice", idiomaticGas);
        vm.serializeUint(r, "assembly", asmGas);
        string memory obj = vm.serializeUint(r, "solidity", solGas);
        vm.serializeString(J, key, obj);
        emit log_named_string(key, string.concat(vm.toString(asmGas), " asm vs ", vm.toString(solGas), " sol"));
    }

    function test_micro() public {
        // 1. path hop (3-hop path, middle hop)
        bytes memory path = abi.encodePacked(
            address(0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48),
            uint24(500),
            address(0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2),
            uint24(3000),
            address(0x6B175474E89094C44Da98b954EedeAC495271d0F),
            uint24(100),
            address(0xdAC17F958D2ee523a2206206994597C13D831ec7)
        );
        (uint256 ga, address a1, uint24 f1, address b1) = v.hopAsm(path, 1);
        (uint256 gs, address a2, uint24 f2, address b2) = v.hopSol(path, 1);
        assertEq(a1, a2);
        assertEq(f1, f2);
        assertEq(b1, b2);
        assertEq(f1, 3000);
        (uint256 gi, address a3, uint24 f3, address b3) = v.hopSlice(path, 1);
        assertEq(a1, a3);
        assertEq(f1, f3);
        assertEq(b1, b3);
        _row("pathHop", ga, gs, gi);

        // 2. CREATE2 pool address (USDC/WETH 0.05%, a real mainnet pool)
        address t0 = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
        address t1 = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
        address p1;
        address p2;
        (ga, p1) = v.poolAsm(t0, t1, 500);
        (gs, p2) = v.poolSol(t0, t1, 500);
        assertEq(p1, p2);
        assertEq(p1, 0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640);
        _row("poolAddress", ga, gs);

        // 3. splice the amount into 4 + 5*32 bytes of calldata
        bytes memory data = abi.encodeWithSelector(bytes4(0x12345678), 1, 2, 3, 4, 5);
        bytes memory o1;
        bytes memory o2;
        (ga, o1) = v.spliceAsm(data, 4 + 32, 7 ether);
        (gs, o2) = v.spliceSol(data, 4 + 32, 7 ether);
        assertEq(o1, o2);
        _row("calldataSplice", ga, gs);

        // 4. branchless select
        uint256 r1;
        uint256 r2;
        (ga, r1) = v.ternaryAsm(false, 11, 22);
        (gs, r2) = v.ternarySol(false, 11, 22);
        assertEq(r1, r2);
        _row("ternary", ga, gs);

        // 5. token transfer (cold recipients, so both pay the same SSTORE)
        ga = v.transferAsm(address(token), address(0xBEEF1), 1 ether);
        gs = v.transferSol(address(token), address(0xBEEF2), 1 ether);
        assertEq(token.balanceOf(address(0xBEEF1)), token.balanceOf(address(0xBEEF2)));
        _row("erc20Transfer", ga, gs);

        // 6. revert bubbling: measure up to the revert, then check what callers see
        // Warm both addresses first so neither measurement pays the cold-access cost.
        _bubbleGas(abi.encodeCall(Variants.bubbleAsm, (address(rev))));
        _bubbleGas(abi.encodeCall(Variants.bubbleSol, (address(rev))));
        ga = _bubbleGas(abi.encodeCall(Variants.bubbleAsm, (address(rev))));
        gs = _bubbleGas(abi.encodeCall(Variants.bubbleSol, (address(rev))));
        _row("revertBubble", ga, gs);

        // 7. guard slot
        ga = v.guardTransient();
        gs = v.guardStorage();
        _row("guardSlot", ga, gs);

        string memory json = vm.serializeString(
            J, "_note", "gas of the operation only (gasleft deltas), Foundry, via_ir, optimizer 2000 runs"
        );
        string memory out = vm.envOr("GAS_OUT", string(""));
        if (bytes(out).length != 0) vm.writeJson(json, string.concat(out, "/micro.json"));
    }

    function _bubbleGas(bytes memory call_) internal returns (uint256) {
        // Both revert, so read the gas from a copy of the logic run in a non-reverting way:
        // the revert itself costs nothing extra beyond copying the data, which both do.
        uint256 g = gasleft();
        (bool ok,) = address(v).call(call_);
        assertFalse(ok);
        return g - gasleft();
    }

    /// The assembly version passes the callee's error through unchanged; the Solidity one hides
    /// it inside CallFailed(bytes). This is the real reason Settler bubbles with assembly.
    function test_bubblePreservesError() public {
        vm.expectRevert(abi.encodeWithSelector(Reverter.Custom.selector, 42, address(rev)));
        v.bubbleAsm(address(rev));

        bytes memory inner = abi.encodeWithSelector(Reverter.Custom.selector, 42, address(rev));
        vm.expectRevert(abi.encodeWithSelector(Variants.CallFailed.selector, inner));
        v.bubbleSol(address(rev));
    }
}
