// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "forge-std/interfaces/IERC20.sol";

import {MiniSettler} from "src/MiniSettler.sol";
import {IMiniSettlerActions} from "src/IMiniSettlerActions.sol";
import {ISignatureTransfer, PERMIT2} from "src/interfaces/ISignatureTransfer.sol";
import {DemoSetup} from "script/DemoSetup.sol";

interface ISwapRouter02 {
    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
    }

    function exactInputSingle(ExactInputSingleParams calldata params) external payable returns (uint256 amountOut);
}

/// @notice One swap of 100 tUSD -> tETH on the same Sepolia pool, three ways:
///         MiniSettler (with and without the final `_settle` hop) and Uniswap's own SwapRouter02.
///
///         Gas is execution gas measured around the call (no 21,000 base cost, no calldata
///         cost, no end-of-transaction refunds). Every touched contract is marked cold with
///         `vm.cool` before each call, so each one is priced like the first call in a fresh
///         transaction.
contract SwapGasSepoliaTest is Test, DemoSetup {
    address constant ROUTER02 = 0x3bFA4769FB09eefC5a80d6E87c3B9C650f7Ae48E;
    bytes32 constant TOKEN_PERMISSIONS_TYPEHASH = keccak256("TokenPermissions(address token,uint256 amount)");
    bytes32 constant PERMIT_TRANSFER_FROM_TYPEHASH = keccak256(
        "PermitTransferFrom(TokenPermissions permitted,address spender,uint256 nonce,uint256 deadline)TokenPermissions(address token,uint256 amount)"
    );
    uint256 constant AMOUNT = 100 ether;

    Demo d;
    address taker;
    uint256 takerKey;

    function setUp() public {
        vm.createSelectFork(vm.envOr("SEPOLIA_RPC_URL", string("https://ethereum-sepolia-rpc.publicnode.com")));
        d = _deployDemo(address(this));
        (taker, takerKey) = makeAddrAndKey("gas bench taker");
        vm.startPrank(taker);
        d.tUSD.faucet();
        d.tETH.faucet(); // nonzero output balance, so no swap pays the first-write 20k for it
        // One-time approvals, done before measuring (both designs need one).
        d.tUSD.approve(address(PERMIT2), type(uint256).max);
        d.tUSD.approve(ROUTER02, type(uint256).max);
        vm.stopPrank();

        // Warm-up swap from someone else: the first swap in a new pool turns its fee
        // accumulators from zero to nonzero, a one-time cost no measured swap should carry.
        address warm = makeAddr("warm-up");
        vm.startPrank(warm);
        d.tUSD.faucet();
        d.tUSD.approve(ROUTER02, type(uint256).max);
        ISwapRouter02(ROUTER02)
            .exactInputSingle(
                ISwapRouter02.ExactInputSingleParams(address(d.tUSD), address(d.tETH), FEE, warm, AMOUNT, 1, 0)
            );
        vm.stopPrank();
    }

    function _coolAll() internal {
        vm.cool(address(d.settler));
        vm.cool(d.pool);
        vm.cool(address(d.tUSD));
        vm.cool(address(d.tETH));
        vm.cool(address(PERMIT2));
        vm.cool(ROUTER02);
        vm.cool(SEPOLIA_UNIV3_FACTORY);
    }

    function _settlerSwap(uint256 nonce, bool viaSettle) internal returns (uint256 gasUsed) {
        ISignatureTransfer.PermitTransferFrom memory permit = ISignatureTransfer.PermitTransferFrom({
            permitted: ISignatureTransfer.TokenPermissions({token: address(d.tUSD), amount: AMOUNT}),
            nonce: nonce,
            deadline: block.timestamp + 1 hours
        });
        bytes32 digest = keccak256(
            abi.encodePacked(
                "\x19\x01",
                PERMIT2.DOMAIN_SEPARATOR(),
                keccak256(
                    abi.encode(
                        PERMIT_TRANSFER_FROM_TYPEHASH,
                        keccak256(abi.encode(TOKEN_PERMISSIONS_TYPEHASH, address(d.tUSD), AMOUNT)),
                        address(d.settler),
                        nonce,
                        permit.deadline
                    )
                )
            )
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(takerKey, digest);
        bytes[] memory actions = new bytes[](1);
        address recipient = viaSettle ? address(d.settler) : taker;
        actions[0] = abi.encodeCall(
            IMiniSettlerActions.UNISWAPV3_VIP,
            (recipient, permit, abi.encodePacked(address(d.tUSD), FEE, address(d.tETH)), abi.encodePacked(r, s, v), 1)
        );
        MiniSettler.Slippage memory slip = viaSettle
            ? MiniSettler.Slippage(taker, IERC20(address(d.tETH)), 1)
            : MiniSettler.Slippage(address(0), IERC20(address(0)), 0);

        _coolAll();
        vm.prank(taker);
        uint256 g = gasleft();
        d.settler.execute(slip, actions);
        gasUsed = g - gasleft();
    }

    function _routerSwap() internal returns (uint256 gasUsed) {
        ISwapRouter02.ExactInputSingleParams memory p = ISwapRouter02.ExactInputSingleParams({
            tokenIn: address(d.tUSD),
            tokenOut: address(d.tETH),
            fee: FEE,
            recipient: taker,
            amountIn: AMOUNT,
            amountOutMinimum: 1,
            sqrtPriceLimitX96: 0
        });
        _coolAll();
        vm.prank(taker);
        uint256 g = gasleft();
        ISwapRouter02(ROUTER02).exactInputSingle(p);
        gasUsed = g - gasleft();
    }

    function test_swapGas() public {
        // Permit2 nonces are a bitmap: nonce 0 writes a fresh 256-bit word (zero -> nonzero,
        // ~20k), later nonces in the same word only flip a bit in a nonzero word.
        uint256 settlerFirst = _settlerSwap(0, true);
        uint256 settlerWarm = _settlerSwap(1, true);
        uint256 settlerDirect = _settlerSwap(2, false);
        uint256 router = _routerSwap();

        emit log_named_uint("settler, first Permit2 nonce in word", settlerFirst);
        emit log_named_uint("settler, warm nonce word, via _settle", settlerWarm);
        emit log_named_uint("settler, warm nonce word, pool pays taker", settlerDirect);
        emit log_named_uint("SwapRouter02 exactInputSingle (pre-approved)", router);

        string memory j = "swap";
        vm.serializeUint(j, "settlerColdNonce", settlerFirst);
        vm.serializeUint(j, "settlerWarmViaSettle", settlerWarm);
        vm.serializeUint(j, "settlerWarmDirect", settlerDirect);
        vm.serializeUint(j, "router02", router);
        vm.serializeUint(j, "block", block.number);
        string memory json =
            vm.serializeString(j, "_note", "100 tUSD -> tETH, Sepolia fork, execution gas with every contract cold");
        string memory out = vm.envOr("GAS_OUT", string(""));
        if (bytes(out).length != 0) vm.writeJson(json, string.concat(out, "/swap.json"));
    }
}
