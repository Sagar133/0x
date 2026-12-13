// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {MiniSettler} from "src/MiniSettler.sol";
import {TestToken} from "src/testnet/TestToken.sol";

interface INonfungiblePositionManager {
    struct MintParams {
        address token0;
        address token1;
        uint24 fee;
        int24 tickLower;
        int24 tickUpper;
        uint256 amount0Desired;
        uint256 amount1Desired;
        uint256 amount0Min;
        uint256 amount1Min;
        address recipient;
        uint256 deadline;
    }

    function createAndInitializePoolIfNecessary(address token0, address token1, uint24 fee, uint160 sqrtPriceX96)
        external
        payable
        returns (address pool);

    function mint(MintParams calldata params)
        external
        payable
        returns (uint256 tokenId, uint128 liquidity, uint256 amount0, uint256 amount1);
}

/// @notice Everything the testnet demo needs, in one place, so the deploy script and the
///         Sepolia fork test run exactly the same code:
///         two faucet tokens, a UniswapV3 pool between them with full-range liquidity, and a
///         MiniSettler pointed at the canonical UniswapV3 factory.
abstract contract DemoSetup {
    // Canonical Uniswap deployments on Sepolia (https://docs.uniswap.org/contracts/v3/reference/deployments).
    address internal constant SEPOLIA_UNIV3_FACTORY = 0x0227628f3F023bb0B980b67D528571c95c6DaC1c;
    address internal constant SEPOLIA_NFPM = 0x1238536071E1c677A632429e3655c799b22cDA52;
    address internal constant SEPOLIA_QUOTER_V2 = 0xEd1f6473345F45b75F8179591dd5bA1888cf2FB3;
    bytes32 internal constant UNIV3_POOL_INIT_HASH = 0xe34f199b19b2b4f47f68442619d555527d244f78a3297ea89325f843f87b8b54;

    uint24 internal constant FEE = 3000; // 0.3%, tick spacing 60
    int24 internal constant MIN_TICK = -887220; // full range, rounded to tick spacing 60
    int24 internal constant MAX_TICK = 887220;

    // Pool starts at 1 tETH = 2,000 tUSD.
    uint256 internal constant PRICE = 2_000;
    uint256 internal constant LIQ_ETH = 50 ether;
    uint256 internal constant LIQ_USD = 100_000 ether;

    struct Demo {
        MiniSettler settler;
        TestToken tUSD;
        TestToken tETH;
        address pool;
    }

    function _deployDemo(address lp) internal returns (Demo memory d) {
        d.tUSD = new TestToken("MiniSettler Test USD", "tUSD", 10_000 ether, LIQ_USD);
        d.tETH = new TestToken("MiniSettler Test ETH", "tETH", 5 ether, LIQ_ETH);

        (address token0, address token1, uint256 amount0, uint256 amount1) = address(d.tETH) < address(d.tUSD)
            ? (address(d.tETH), address(d.tUSD), LIQ_ETH, LIQ_USD)
            : (address(d.tUSD), address(d.tETH), LIQ_USD, LIQ_ETH);

        // sqrtPriceX96 = sqrt(amount1 / amount0) * 2^96 = sqrt((amount1 << 192) / amount0).
        // Uses the whole-unit price so the shift cannot overflow.
        uint160 sqrtPriceX96 = token0 == address(d.tETH)
            ? uint160(_sqrt(PRICE << 192))
            : uint160(_sqrt((uint256(1) << 192) / PRICE));

        INonfungiblePositionManager nfpm = INonfungiblePositionManager(SEPOLIA_NFPM);
        d.pool = nfpm.createAndInitializePoolIfNecessary(token0, token1, FEE, sqrtPriceX96);

        d.tUSD.approve(address(nfpm), LIQ_USD);
        d.tETH.approve(address(nfpm), LIQ_ETH);
        nfpm.mint(
            INonfungiblePositionManager.MintParams({
                token0: token0,
                token1: token1,
                fee: FEE,
                tickLower: MIN_TICK,
                tickUpper: MAX_TICK,
                amount0Desired: amount0,
                amount1Desired: amount1,
                amount0Min: 0,
                amount1Min: 0,
                recipient: lp,
                deadline: block.timestamp + 1 hours // the tx lands in a later block than the simulation
            })
        );

        d.settler = new MiniSettler(SEPOLIA_UNIV3_FACTORY, UNIV3_POOL_INIT_HASH);
    }

    function _sqrt(uint256 x) internal pure returns (uint256 y) {
        if (x == 0) return 0;
        y = x;
        uint256 z = (x + 1) / 2;
        while (z < y) {
            y = z;
            z = (x / z + z) / 2;
        }
    }
}
