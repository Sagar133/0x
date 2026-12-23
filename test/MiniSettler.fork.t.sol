// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "forge-std/interfaces/IERC20.sol";

import {MiniSettler} from "src/MiniSettler.sol";
import {IMiniSettlerActions} from "src/IMiniSettlerActions.sol";
import {ISignatureTransfer, PERMIT2} from "src/interfaces/ISignatureTransfer.sol";
import {IUniswapV3Pool, IUniswapV3SwapCallback} from "src/interfaces/IUniswapV3Pool.sol";

/// @notice End-to-end tests against live Ethereum mainnet state: the real Permit2 and real
///         UniswapV3 pools. Nothing under test is mocked.
///
///         Set MAINNET_RPC_URL to pin your own node; otherwise a public RPC is used at the
///         latest block (non-archive public nodes cannot serve old blocks).
contract MiniSettlerForkTest is Test {
    IERC20 constant USDC = IERC20(0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48);
    IERC20 constant WETH = IERC20(0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2);
    IERC20 constant DAI = IERC20(0x6B175474E89094C44Da98b954EedeAC495271d0F);

    bytes32 constant TOKEN_PERMISSIONS_TYPEHASH = keccak256("TokenPermissions(address token,uint256 amount)");
    bytes32 constant PERMIT_TRANSFER_FROM_TYPEHASH = keccak256(
        "PermitTransferFrom(TokenPermissions permitted,address spender,uint256 nonce,uint256 deadline)TokenPermissions(address token,uint256 amount)"
    );

    MiniSettler settler;
    // Not a well-known key such as 0xA11CE: on mainnet those addresses have been given code
    // with EIP-7702 delegations, which makes Permit2 check signatures through ERC-1271 instead.
    uint256 takerKey;
    address taker;
    address attacker = makeAddr("attacker");
    /// BNB: reverts on approve(spender, 0).
    address constant BNB = 0xB8c77482e45F1F44dE1745F52C74426C631bDD52;
    /// Uniswap V2 router: pulls the sell token with transferFrom.
    address constant V2_ROUTER = 0x7a250d5630B4cF539739dF2C5dAcb4c659F2488D;

    uint256 constant SELL = 1_000e6; // 1,000 USDC

    function setUp() public {
        vm.createSelectFork(vm.envOr("MAINNET_RPC_URL", string("https://ethereum-rpc.publicnode.com")));
        settler = new MiniSettler(
            0x1F98431c8aD98523631AE4a59f267346ea31F984,
            0xe34f199b19b2b4f47f68442619d555527d244f78a3297ea89325f843f87b8b54
        );
        (taker, takerKey) = makeAddrAndKey("mini-settler taker");
        assertEq(taker.code.length, 0, "taker must be a plain EOA");

        deal(address(USDC), taker, SELL);
        // One-time, standard Permit2 setup: the taker approves Permit2, never the settler.
        vm.prank(taker);
        USDC.approve(address(PERMIT2), type(uint256).max);
    }

    // ---------------------------------------------------------------- helpers

    function _permit(IERC20 token, uint256 amount, uint256 nonce)
        internal
        view
        returns (ISignatureTransfer.PermitTransferFrom memory)
    {
        return ISignatureTransfer.PermitTransferFrom({
            permitted: ISignatureTransfer.TokenPermissions({token: address(token), amount: amount}),
            nonce: nonce,
            deadline: block.timestamp + 1 hours
        });
    }

    function _sign(ISignatureTransfer.PermitTransferFrom memory p, address spender, uint256 key)
        internal
        view
        returns (bytes memory)
    {
        bytes32 structHash = keccak256(
            abi.encode(
                PERMIT_TRANSFER_FROM_TYPEHASH,
                keccak256(abi.encode(TOKEN_PERMISSIONS_TYPEHASH, p.permitted.token, p.permitted.amount)),
                spender,
                p.nonce,
                p.deadline
            )
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", PERMIT2.DOMAIN_SEPARATOR(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        return abi.encodePacked(r, s, v);
    }

    function _noSlippage() internal pure returns (MiniSettler.Slippage memory) {
        return MiniSettler.Slippage({recipient: address(0), buyToken: IERC20(address(0)), minAmountOut: 0});
    }

    function _assertNoCustody() internal view {
        assertEq(USDC.balanceOf(address(settler)), 0, "settler kept USDC");
        assertEq(WETH.balanceOf(address(settler)), 0, "settler kept WETH");
        assertEq(DAI.balanceOf(address(settler)), 0, "settler kept DAI");
    }

    // ---------------------------------------------------------------- happy paths

    /// VIP: Permit2 pays the pool from the taker's wallet inside the callback, and the pool pays
    /// the taker directly. Zero custody.
    function test_vip_singleHop_usdcToWeth() public {
        ISignatureTransfer.PermitTransferFrom memory p = _permit(USDC, SELL, 0);
        bytes[] memory actions = new bytes[](1);
        actions[0] = abi.encodeCall(
            IMiniSettlerActions.UNISWAPV3_VIP,
            (taker, p, abi.encodePacked(USDC, uint24(500), WETH), _sign(p, address(settler), takerKey), 1)
        );

        vm.prank(taker);
        uint256 g = gasleft();
        settler.execute(_noSlippage(), actions);
        emit log_named_uint("gas: VIP USDC->WETH", g - gasleft());

        assertEq(USDC.balanceOf(taker), 0, "taker USDC not spent");
        assertGt(WETH.balanceOf(taker), 0, "taker got no WETH");
        _assertNoCustody();
    }

    /// VIP multihop USDC -> WETH -> DAI. With a stable-to-stable round trip we can assert a tight
    /// price bound without an oracle: fees are 0.05% + 0.3%.
    function test_vip_multiHop_usdcToWethToDai() public {
        ISignatureTransfer.PermitTransferFrom memory p = _permit(USDC, SELL, 0);
        bytes[] memory actions = new bytes[](1);
        actions[0] = abi.encodeCall(
            IMiniSettlerActions.UNISWAPV3_VIP,
            (
                taker,
                p,
                abi.encodePacked(USDC, uint24(500), WETH, uint24(3000), DAI),
                _sign(p, address(settler), takerKey),
                985e18
            )
        );

        vm.prank(taker);
        settler.execute(_noSlippage(), actions);

        assertGt(DAI.balanceOf(taker), 985e18, "bad DAI fill");
        assertLt(DAI.balanceOf(taker), 1_015e18, "implausible DAI fill");
        _assertNoCustody();
    }

    /// Custody path: pull funds into the settler, split 50/50 across two fee tiers, then the
    /// final slippage check sends the total output to the taker.
    function test_custody_splitAcrossPools_thenSettle() public {
        ISignatureTransfer.PermitTransferFrom memory p = _permit(USDC, SELL, 0);
        bytes[] memory actions = new bytes[](3);
        actions[0] = abi.encodeCall(
            IMiniSettlerActions.TRANSFER_FROM, (address(settler), p, _sign(p, address(settler), takerKey))
        );
        // 50% of current balance, then 100% of what is left.
        actions[1] = abi.encodeCall(
            IMiniSettlerActions.UNISWAPV3, (address(settler), 5_000, abi.encodePacked(USDC, uint24(500), WETH), 0)
        );
        actions[2] = abi.encodeCall(
            IMiniSettlerActions.UNISWAPV3, (address(settler), 10_000, abi.encodePacked(USDC, uint24(3000), WETH), 0)
        );

        vm.prank(taker);
        uint256 out = settler.execute(MiniSettler.Slippage(taker, WETH, 1), actions);

        assertEq(WETH.balanceOf(taker), out, "reported != received");
        assertGt(out, 0);
        _assertNoCustody();
    }

    /// BASIC through a real venue that pulls with an allowance (the Uniswap V2 router).
    /// TRANSFER_FROM pulls the USDC in, BASIC sells all of it, and the final check pays the taker.
    function test_basic_uniswapV2Router_usdcToWeth() public {
        ISignatureTransfer.PermitTransferFrom memory p = _permit(USDC, SELL, 0);
        address[] memory path = new address[](2);
        path[0] = address(USDC);
        path[1] = address(WETH);
        bytes memory swapCall = abi.encodeCall(
            IUniswapV2Router.swapExactTokensForTokens, (0, 1, path, address(settler), block.timestamp + 1 hours)
        );
        uint256 amountInOffset = 4; // first argument; BASIC overwrites it with the sold amount

        bytes[] memory actions = new bytes[](2);
        actions[0] = abi.encodeCall(
            IMiniSettlerActions.TRANSFER_FROM, (address(settler), p, _sign(p, address(settler), takerKey))
        );
        actions[1] =
            abi.encodeCall(IMiniSettlerActions.BASIC, (address(USDC), 10_000, V2_ROUTER, amountInOffset, swapCall));

        vm.prank(taker);
        uint256 out = settler.execute(MiniSettler.Slippage(taker, WETH, 1), actions);

        assertGt(out, 0, "no output");
        assertEq(WETH.balanceOf(taker), out, "recipient balance != reported output");
        assertEq(USDC.balanceOf(taker), 0, "taker USDC not spent");
        assertEq(USDC.allowance(address(settler), V2_ROUTER), 0, "approval left on the router");
        _assertNoCustody();
    }

    /// BNB reverts on `approve(spender, 0)`. A full fill leaves nothing to clear, so BASIC must
    /// not call approve(0) and the sale must work.
    function test_basic_bnb_fullFill_v2Router() public {
        IERC20 bnb = IERC20(BNB);
        uint256 amount = 10e18;
        deal(address(bnb), address(settler), amount);
        assertEq(bnb.balanceOf(address(settler)), amount, "deal could not fund the settler with BNB");

        address[] memory path = new address[](2);
        path[0] = address(bnb);
        path[1] = address(WETH);
        bytes memory swapCall = abi.encodeCall(
            IUniswapV2Router.swapExactTokensForTokens, (0, 1, path, address(settler), block.timestamp + 1 hours)
        );
        bytes[] memory actions = new bytes[](1);
        actions[0] = abi.encodeCall(IMiniSettlerActions.BASIC, (address(bnb), 10_000, V2_ROUTER, 4, swapCall));

        vm.prank(taker);
        uint256 out = settler.execute(MiniSettler.Slippage(taker, WETH, 1), actions);

        assertGt(out, 0, "no output");
        assertEq(WETH.balanceOf(taker), out, "recipient balance != reported output");
        assertEq(bnb.balanceOf(address(settler)), 0, "settler kept BNB");
        assertEq(bnb.allowance(address(settler), V2_ROUTER), 0, "approval left on the router");
    }

    /// A target that takes less than it was approved for must not keep the rest of the allowance.
    function test_basic_noLeftoverApproval_whenTargetTakesLess() public {
        PartialPuller puller = new PartialPuller();
        deal(address(USDC), address(settler), SELL);
        bytes[] memory actions = new bytes[](1);
        actions[0] = abi.encodeCall(
            IMiniSettlerActions.BASIC,
            (address(USDC), 10_000, address(puller), 4 + 32, abi.encodeCall(PartialPuller.pull, (USDC, 0)))
        );

        vm.prank(taker);
        settler.execute(_noSlippage(), actions);

        assertEq(USDC.balanceOf(address(puller)), SELL / 2, "target should have taken half");
        assertEq(USDC.allowance(address(settler), address(puller)), 0, "leftover approval");
    }

    /// A target's revert reaches the caller byte for byte.
    function test_basic_targetRevertBubbles() public {
        PartialPuller puller = new PartialPuller();
        deal(address(USDC), address(settler), SELL);
        bytes[] memory actions = new bytes[](1);
        actions[0] = abi.encodeCall(
            IMiniSettlerActions.BASIC,
            (address(USDC), 10_000, address(puller), 4, abi.encodeCall(PartialPuller.fail, (uint256(0))))
        );
        vm.prank(taker);
        vm.expectRevert(abi.encodeWithSelector(PartialPuller.Boom.selector, uint256(0x1234)));
        settler.execute(_noSlippage(), actions);
    }

    /// USDT-like token: `approve` returns nothing and refuses a nonzero -> nonzero change.
    function test_basic_usdtLikeToken_leftoverCleared() public {
        UsdtLike usdt = new UsdtLike();
        PartialPuller puller = new PartialPuller();
        usdt.mint(address(settler), SELL);
        bytes[] memory actions = new bytes[](2);
        // Two rounds, each approving half of the then-current balance. The first leaves an unused
        // allowance, which is cleared to 0 afterwards, so round two starts from 0 and never does
        // a nonzero -> nonzero approve. (`forceApprove` would also survive that case, but this
        // test does not exercise it.)
        for (uint256 i; i < 2; ++i) {
            actions[i] = abi.encodeCall(
                IMiniSettlerActions.BASIC,
                (
                    address(usdt),
                    5_000,
                    address(puller),
                    4 + 32,
                    abi.encodeCall(PartialPuller.pull, (IERC20(address(usdt)), 0))
                )
            );
        }
        vm.prank(taker);
        settler.execute(_noSlippage(), actions);
        assertEq(usdt.allowance(address(settler), address(puller)), 0, "leftover approval");
        assertGt(usdt.balanceOf(address(puller)), 0, "target took nothing");
    }

    // ---------------------------------------------------------------- slippage

    function test_revert_finalSlippage() public {
        ISignatureTransfer.PermitTransferFrom memory p = _permit(USDC, SELL, 0);
        bytes[] memory actions = new bytes[](2);
        actions[0] = abi.encodeCall(
            IMiniSettlerActions.TRANSFER_FROM, (address(settler), p, _sign(p, address(settler), takerKey))
        );
        actions[1] = abi.encodeCall(
            IMiniSettlerActions.UNISWAPV3, (address(settler), 10_000, abi.encodePacked(USDC, uint24(500), WETH), 0)
        );

        vm.prank(taker);
        vm.expectPartialRevert(MiniSettler.TooMuchSlippage.selector);
        settler.execute(MiniSettler.Slippage(taker, WETH, type(uint256).max), actions);
    }

    function test_revert_perLegSlippage() public {
        ISignatureTransfer.PermitTransferFrom memory p = _permit(USDC, SELL, 0);
        bytes[] memory actions = new bytes[](1);
        actions[0] = abi.encodeCall(
            IMiniSettlerActions.UNISWAPV3_VIP,
            (
                taker,
                p,
                abi.encodePacked(USDC, uint24(500), WETH),
                _sign(p, address(settler), takerKey),
                type(uint256).max
            )
        );

        vm.prank(taker);
        vm.expectPartialRevert(MiniSettler.TooMuchSlippage.selector);
        settler.execute(_noSlippage(), actions);
    }

    // ---------------------------------------------------------------- attacks

    /// A front-runner copies the taker's signed permit into their own transaction. Permit2
    /// checks the signature against `owner = msg.sender of execute`, so it fails.
    function test_attack_stolenPermitSignature() public {
        ISignatureTransfer.PermitTransferFrom memory p = _permit(USDC, SELL, 0);
        bytes memory sig = _sign(p, address(settler), takerKey);
        bytes[] memory actions = new bytes[](1);
        actions[0] = abi.encodeCall(
            IMiniSettlerActions.UNISWAPV3_VIP, (attacker, p, abi.encodePacked(USDC, uint24(500), WETH), sig, 0)
        );

        vm.prank(attacker);
        vm.expectRevert(); // Permit2: InvalidSigner
        settler.execute(_noSlippage(), actions);
        assertEq(USDC.balanceOf(taker), SELL, "taker lost funds");
    }

    /// A signature can only be spent once (Permit2 nonce).
    function test_attack_replayPermit() public {
        deal(address(USDC), taker, 2 * SELL);
        ISignatureTransfer.PermitTransferFrom memory p = _permit(USDC, SELL, 0);
        bytes[] memory actions = new bytes[](1);
        actions[0] = abi.encodeCall(
            IMiniSettlerActions.UNISWAPV3_VIP,
            (taker, p, abi.encodePacked(USDC, uint24(500), WETH), _sign(p, address(settler), takerKey), 0)
        );

        vm.startPrank(taker);
        settler.execute(_noSlippage(), actions);
        vm.expectRevert(); // Permit2: InvalidNonce
        settler.execute(_noSlippage(), actions);
        vm.stopPrank();
    }

    /// Anyone calling the callback directly, e.g. a fake pool demanding payment, is rejected.
    /// Uses a typed call: `expectRevert` on a low-level `.call` does not fail the test when the
    /// call succeeds, so a version of this test using `.call` passed even with the guard deleted.
    function test_attack_directCallback() public {
        deal(address(USDC), address(settler), SELL); // even if the settler held funds
        bytes memory cbData = abi.encode(false, address(USDC), _permit(USDC, 0, 0), "");
        vm.prank(attacker);
        vm.expectRevert(MiniSettler.InvalidCallback.selector);
        IUniswapV3SwapCallback(address(settler)).uniswapV3SwapCallback(int256(SELL), 0, cbData);
        assertEq(USDC.balanceOf(attacker), 0, "attacker drained settler");
    }

    /// BASIC must not be usable to make the settler call Permit2 (it would spend whatever
    /// signature the attacker supplies, as the settler).
    function test_attack_basicTargetsPermit2() public {
        bytes[] memory actions = new bytes[](1);
        actions[0] =
            abi.encodeCall(IMiniSettlerActions.BASIC, (address(USDC), 0, address(PERMIT2), 0, abi.encode(uint256(0))));
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(MiniSettler.ConfusedDeputy.selector, address(PERMIT2)));
        settler.execute(_noSlippage(), actions);
    }

    /// BASIC calling a real pool's `swap` directly triggers a callback the settler did not arm,
    /// so the pool can never be paid from the settler's balance through it.
    function test_attack_basicTriggersUnexpectedCallback() public {
        deal(address(USDC), address(settler), SELL);
        address pool = 0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640; // USDC/WETH 0.05%
        bytes memory swapCall = abi.encodeCall(
            IUniswapV3Pool.swap,
            (attacker, true, int256(SELL), 4295128740, abi.encode(false, address(USDC), _permit(USDC, 0, 0), ""))
        );
        bytes[] memory actions = new bytes[](1);
        // BASIC writes the sell amount (0 here) into `data` at `offset`. Point it at the last
        // word, the empty `sig` length inside the callback data, which is already 0.
        actions[0] = abi.encodeCall(IMiniSettlerActions.BASIC, (address(USDC), 0, pool, swapCall.length - 32, swapCall));

        vm.prank(attacker);
        vm.expectRevert(MiniSettler.InvalidCallback.selector);
        settler.execute(_noSlippage(), actions);
    }

    // ---------------------------------------------------------------- known limit

    /// Makes the settler call WETH.approve(spender, max). `offset` points at spare bytes after the
    /// real arguments, so the amount BASIC writes changes nothing.
    function _plantWethAllowance(address spender) internal {
        bytes memory data = abi.encodePacked(abi.encodeCall(IERC20.approve, (spender, type(uint256).max)), bytes32(0));
        bytes[] memory actions = new bytes[](1);
        actions[0] = abi.encodeCall(IMiniSettlerActions.BASIC, (address(USDC), 0, address(WETH), 68, data));
        vm.prank(attacker);
        settler.execute(_noSlippage(), actions);
    }

    /// Known limit, not a goal: anyone can leave an allowance from the settler. It is worth
    /// nothing while the settler is empty.
    function test_known_basicCanPlantAllowance() public {
        _plantWethAllowance(attacker);
        assertEq(WETH.allowance(address(settler), attacker), type(uint256).max, "expected the known limit");
        _assertNoCustody();
    }

    /// What a planted allowance is worth when a taker routes through attacker code while the
    /// settler holds WETH: everything above the taker's minimum, and nothing below it.
    function test_known_plantedAllowance_lossStopsAtMinimum() public {
        uint256 snap = vm.snapshotState();
        uint256 bought = _swapThenCallVenue(new GreedyVenue(WETH, attacker, 0), 1);
        assertGt(bought, 0, "no output");
        assertEq(WETH.balanceOf(attacker), 0, "venue took WETH without an allowance");
        vm.revertToState(snap);

        uint256 min = bought * 99 / 100;
        GreedyVenue venue = new GreedyVenue(WETH, attacker, min);
        _plantWethAllowance(address(venue));
        assertEq(_swapThenCallVenue(venue, min), min, "taker must still get the minimum");
        assertEq(WETH.balanceOf(attacker), bought - min, "attacker takes the rest");
        vm.revertToState(snap);

        // Taking one wei more fails the final check, so the whole swap reverts.
        venue = new GreedyVenue(WETH, attacker, min - 1);
        _plantWethAllowance(address(venue));
        bytes[] memory actions = _venueActions(venue);
        vm.prank(taker);
        vm.expectRevert(abi.encodeWithSelector(MiniSettler.TooMuchSlippage.selector, WETH, min, min - 1));
        settler.execute(MiniSettler.Slippage(taker, WETH, min), actions);
    }

    function _swapThenCallVenue(GreedyVenue venue, uint256 min) internal returns (uint256) {
        bytes[] memory actions = _venueActions(venue);
        vm.prank(taker);
        return settler.execute(MiniSettler.Slippage(taker, WETH, min), actions);
    }

    /// Sell USDC for WETH into the settler, then call the venue.
    function _venueActions(GreedyVenue venue) internal view returns (bytes[] memory actions) {
        ISignatureTransfer.PermitTransferFrom memory p = _permit(USDC, SELL, 0);
        actions = new bytes[](2);
        actions[0] = abi.encodeCall(
            IMiniSettlerActions.UNISWAPV3_VIP,
            (address(settler), p, abi.encodePacked(USDC, uint24(500), WETH), _sign(p, address(settler), takerKey), 1)
        );
        actions[1] = abi.encodeCall(
            IMiniSettlerActions.BASIC,
            (address(DAI), 0, address(venue), 4, abi.encodeCall(GreedyVenue.swap, (uint256(0))))
        );
    }

    function test_revert_permitNotFirst() public {
        deal(address(USDC), address(settler), SELL); // so the first action has something to sell
        ISignatureTransfer.PermitTransferFrom memory p = _permit(USDC, SELL, 0);
        bytes[] memory actions = new bytes[](2);
        actions[0] = abi.encodeCall(
            IMiniSettlerActions.UNISWAPV3, (address(settler), 10_000, abi.encodePacked(USDC, uint24(500), WETH), 0)
        );
        actions[1] = abi.encodeCall(
            IMiniSettlerActions.TRANSFER_FROM, (address(settler), p, _sign(p, address(settler), takerKey))
        );
        vm.prank(taker);
        vm.expectRevert(abi.encodeWithSelector(MiniSettler.PermitOnlyFirst.selector, 1));
        settler.execute(_noSlippage(), actions);
    }

    function test_revert_vipTokenMismatch() public {
        ISignatureTransfer.PermitTransferFrom memory p = _permit(USDC, SELL, 0);
        bytes[] memory actions = new bytes[](1);
        actions[0] = abi.encodeCall(
            IMiniSettlerActions.UNISWAPV3_VIP,
            (taker, p, abi.encodePacked(WETH, uint24(500), USDC), _sign(p, address(settler), takerKey), 0)
        );
        vm.prank(taker);
        vm.expectRevert(abi.encodeWithSelector(MiniSettler.TokenMismatch.selector, address(USDC), address(WETH)));
        settler.execute(_noSlippage(), actions);
    }

    /// Pool derivation must match the factory's own registry, or every callback check is
    /// meaningless. Checked in both token orders and across fee tiers.
    function test_poolDerivationMatchesFactory() public {
        MiniSettlerHarness h = new MiniSettlerHarness();
        uint24[3] memory fees = [uint24(500), 3000, 10000];
        for (uint256 i; i < fees.length; ++i) {
            (, bytes memory ret) = 0x1F98431c8aD98523631AE4a59f267346ea31F984
            .staticcall(
                abi.encodeWithSignature("getPool(address,address,uint24)", address(WETH), address(USDC), fees[i])
            );
            address expected = abi.decode(ret, (address));
            assertTrue(expected != address(0));
            assertEq(h.pool(address(USDC), address(WETH), fees[i]), expected);
            assertEq(h.pool(address(WETH), address(USDC), fees[i]), expected);
        }
    }
}

contract MiniSettlerHarness is MiniSettler {
    constructor()
        MiniSettler(
            0x1F98431c8aD98523631AE4a59f267346ea31F984,
            0xe34f199b19b2b4f47f68442619d555527d244f78a3297ea89325f843f87b8b54
        )
    {}

    function pool(address a, address b, uint24 fee) external view returns (address) {
        return _uniV3Pool(a, b, fee);
    }
}

interface IUniswapV2Router {
    function swapExactTokensForTokens(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external returns (uint256[] memory amounts);
}

/// @dev Test-only BASIC target. `pull` takes half of the amount BASIC wrote into `amount`.
contract PartialPuller {
    error Boom(uint256 code);

    function pull(IERC20 token, uint256 amount) external {
        (bool ok,) = address(token).call(abi.encodeCall(IERC20.transferFrom, (msg.sender, address(this), amount / 2)));
        require(ok, "pull failed");
    }

    function fail(uint256) external pure {
        revert Boom(0x1234);
    }
}

/// @dev Minimal USDT-like token: no return values, and `approve` reverts on nonzero -> nonzero.
contract UsdtLike {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function approve(address spender, uint256 amount) external {
        require(amount == 0 || allowance[msg.sender][spender] == 0, "USDT: reset first");
        allowance[msg.sender][spender] = amount;
    }

    function transferFrom(address from, address to, uint256 amount) external {
        allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
    }

    function transfer(address to, uint256 amount) external {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
    }
}

/// @dev Test-only venue that also takes the settler's WETH, down to `leave`, if it has an allowance.
contract GreedyVenue {
    IERC20 immutable weth;
    address immutable to;
    uint256 immutable leave;

    constructor(IERC20 weth_, address to_, uint256 leave_) {
        (weth, to, leave) = (weth_, to_, leave_);
    }

    function swap(uint256) external {
        uint256 bal = weth.balanceOf(msg.sender);
        if (weth.allowance(msg.sender, address(this)) != 0 && bal > leave) {
            weth.transferFrom(msg.sender, to, bal - leave);
        }
    }
}
