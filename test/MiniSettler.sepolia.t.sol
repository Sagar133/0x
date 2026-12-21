// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "forge-std/interfaces/IERC20.sol";

import {MiniSettler} from "src/MiniSettler.sol";
import {IMiniSettlerActions} from "src/IMiniSettlerActions.sol";
import {ISignatureTransfer, PERMIT2} from "src/interfaces/ISignatureTransfer.sol";
import {DemoSetup} from "script/DemoSetup.sol";

interface IQuoterV2 {
    struct QuoteExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint256 amountIn;
        uint24 fee;
        uint160 sqrtPriceLimitX96;
    }

    function quoteExactInputSingle(QuoteExactInputSingleParams memory params)
        external
        returns (uint256 amountOut, uint160, uint32, uint256);
}

/// @notice Runs the exact testnet deployment (script/DemoSetup.sol) on a Sepolia fork, then does
///         what the web UI does: faucet, approve Permit2, sign, swap. If this passes, the deploy
///         script and the UI's call shapes work on the real Sepolia contracts.
contract MiniSettlerSepoliaTest is Test, DemoSetup {
    bytes32 constant TOKEN_PERMISSIONS_TYPEHASH = keccak256("TokenPermissions(address token,uint256 amount)");
    bytes32 constant PERMIT_TRANSFER_FROM_TYPEHASH = keccak256(
        "PermitTransferFrom(TokenPermissions permitted,address spender,uint256 nonce,uint256 deadline)TokenPermissions(address token,uint256 amount)"
    );

    Demo d;
    address taker;
    uint256 takerKey;

    function setUp() public {
        vm.createSelectFork(vm.envOr("SEPOLIA_RPC_URL", string("https://ethereum-sepolia-rpc.publicnode.com")));
        d = _deployDemo(address(this));
        (taker, takerKey) = makeAddrAndKey("sepolia demo taker");
    }

    function test_poolMatchesFactory() public view {
        (, bytes memory ret) = SEPOLIA_UNIV3_FACTORY.staticcall(
            abi.encodeWithSignature("getPool(address,address,uint24)", address(d.tUSD), address(d.tETH), FEE)
        );
        assertEq(abi.decode(ret, (address)), d.pool);
        assertGt(d.pool.code.length, 0);
    }

    function test_swapBothWaysLikeTheUI() public {
        vm.startPrank(taker);
        d.tUSD.faucet();
        d.tUSD.approve(address(PERMIT2), type(uint256).max);
        vm.stopPrank();

        // 1,000 tUSD -> tETH, about 0.5 tETH at the starting price.
        uint256 out = _swap(IERC20(address(d.tUSD)), IERC20(address(d.tETH)), 1_000 ether, 1);
        assertApproxEqRel(out, 0.5 ether, 0.02e18); // 0.3% fee + ~1% price impact
        assertEq(d.tETH.balanceOf(taker), out);
        assertEq(d.tUSD.balanceOf(taker), 9_000 ether);

        // and back
        vm.prank(taker);
        d.tETH.approve(address(PERMIT2), type(uint256).max);
        uint256 back = _swap(IERC20(address(d.tETH)), IERC20(address(d.tUSD)), out, 2);
        assertApproxEqRel(back, 1_000 ether, 0.01e18); // impact reverses; two 0.3% fees remain
        assertLt(back, 1_000 ether);

        // The settler keeps nothing.
        assertEq(d.tUSD.balanceOf(address(d.settler)), 0);
        assertEq(d.tETH.balanceOf(address(d.settler)), 0);
    }

    function test_quoterMatchesExecution() public {
        vm.startPrank(taker);
        d.tUSD.faucet();
        d.tUSD.approve(address(PERMIT2), type(uint256).max);
        vm.stopPrank();

        (uint256 quoted,,,) = IQuoterV2(SEPOLIA_QUOTER_V2)
            .quoteExactInputSingle(
                IQuoterV2.QuoteExactInputSingleParams(address(d.tUSD), address(d.tETH), 2_500 ether, FEE, 0)
            );
        uint256 out = _swap(IERC20(address(d.tUSD)), IERC20(address(d.tETH)), 2_500 ether, 7);
        assertEq(out, quoted);
    }

    function test_revert_minOutTooHigh() public {
        vm.startPrank(taker);
        d.tUSD.faucet();
        d.tUSD.approve(address(PERMIT2), type(uint256).max);
        vm.stopPrank();

        (ISignatureTransfer.PermitTransferFrom memory permit, bytes memory sig) =
            _signed(IERC20(address(d.tUSD)), 1_000 ether, 3);
        bytes[] memory actions = _vip(permit, sig, IERC20(address(d.tUSD)), IERC20(address(d.tETH)));
        vm.prank(taker);
        vm.expectRevert();
        d.settler.execute(MiniSettler.Slippage(taker, IERC20(address(d.tETH)), 1 ether), actions);
    }

    // ---------------------------------------------------------------- helpers (mirror docs/app.js)

    function _swap(IERC20 sell, IERC20 buy, uint256 amount, uint256 nonce) internal returns (uint256 out) {
        (ISignatureTransfer.PermitTransferFrom memory permit, bytes memory sig) = _signed(sell, amount, nonce);
        bytes[] memory actions = _vip(permit, sig, sell, buy);
        vm.prank(taker);
        out = d.settler.execute(MiniSettler.Slippage(taker, buy, 1), actions);
    }

    function _vip(ISignatureTransfer.PermitTransferFrom memory permit, bytes memory sig, IERC20 sell, IERC20 buy)
        internal
        view
        returns (bytes[] memory actions)
    {
        actions = new bytes[](1);
        // Output goes to the settler, then `_settle` checks slippage on the settler's balance
        // and forwards it to the taker.
        actions[0] = abi.encodeCall(
            IMiniSettlerActions.UNISWAPV3_VIP,
            (address(d.settler), permit, abi.encodePacked(address(sell), FEE, address(buy)), sig, 0)
        );
    }

    function _signed(IERC20 token, uint256 amount, uint256 nonce)
        internal
        view
        returns (ISignatureTransfer.PermitTransferFrom memory permit, bytes memory sig)
    {
        permit = ISignatureTransfer.PermitTransferFrom({
            permitted: ISignatureTransfer.TokenPermissions({token: address(token), amount: amount}),
            nonce: nonce,
            deadline: block.timestamp + 1 hours
        });
        bytes32 structHash = keccak256(
            abi.encode(
                PERMIT_TRANSFER_FROM_TYPEHASH,
                keccak256(abi.encode(TOKEN_PERMISSIONS_TYPEHASH, address(token), amount)),
                address(d.settler),
                nonce,
                permit.deadline
            )
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", PERMIT2.DOMAIN_SEPARATOR(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(takerKey, digest);
        sig = abi.encodePacked(r, s, v);
    }
}
