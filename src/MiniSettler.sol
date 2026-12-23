// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {ISignatureTransfer, PERMIT2} from "./interfaces/ISignatureTransfer.sol";
import {IUniswapV3Pool, IUniswapV3SwapCallback} from "./interfaces/IUniswapV3Pool.sol";
import {IMiniSettlerActions} from "./IMiniSettlerActions.sol";
import {SafeTransfer} from "./lib/SafeTransfer.sol";

/// @title MiniSettler
/// @notice A small, readable settlement contract modeled on the architecture of 0x Settler.
///
///         Design rules:
///         - Takers never approve it, and it is meant to hold no funds between transactions.
///           Taker funds come in only through a single-use Permit2 signature.
///         - It may have given allowances to others. BASIC can call a token's `approve`, so
///           anyone can leave one. Safety rests on holding no funds between transactions and
///           on the final slippage check, not on having no allowances.
///         - A swap is a list of actions run in order, then one slippage check on the
///           settler's own balance.
///         - There are no external callback functions. Before calling a pool, the settler
///           records the one address and selector it expects a callback from in transient
///           storage. `fallback` accepts exactly that callback once.
///         - Pools are never taken from user input. Their addresses are derived with CREATE2
///           from the UniswapV3 factory and init code hash, so a callback can only come from
///           genuine UniswapV3 code.
contract MiniSettler {
    using SafeTransfer for IERC20;

    struct Slippage {
        address recipient;
        IERC20 buyToken;
        uint256 minAmountOut;
    }

    uint256 internal constant BPS = 10_000;

    /// @dev Set once at deployment so one bytecode works on every chain. They pin which code a
    ///      callback may come from, so they are immutable: changing them later would let an
    ///      admin point the callback guard at any contract.
    address internal immutable UNIV3_FACTORY;
    bytes32 internal immutable UNIV3_INIT_HASH;

    /// @dev Canonical UniswapV3 deployment (Ethereum mainnet).
    address internal constant MAINNET_UNIV3_FACTORY = 0x1F98431c8aD98523631AE4a59f267346ea31F984;
    /// @dev keccak256 of the UniswapV3Pool creation code. The same on every chain that runs the
    ///      canonical pool bytecode, Sepolia included.
    bytes32 internal constant UNIV3_POOL_INIT_HASH = 0xe34f199b19b2b4f47f68442619d555527d244f78a3297ea89325f843f87b8b54;

    // TickMath.MIN_SQRT_RATIO + 1 and TickMath.MAX_SQRT_RATIO - 1: "no price limit".
    uint160 internal constant MIN_SQRT_RATIO_PLUS_ONE = 4295128740;
    uint160 internal constant MAX_SQRT_RATIO_MINUS_ONE = 1461446703485210103287273052203988822378723970341;

    uint256 internal constant ADDR = 20;
    uint256 internal constant HOP = 23; // fee (3) + token (20)

    /// @dev The taker for the current swap. Nonzero while a swap is running, so it doubles as a
    ///      reentrancy guard for `execute`.
    address private transient _payer;
    /// @dev The one (caller, selector) pair the fallback will accept as a callback.
    address private transient _expectedCaller;
    bytes4 private transient _expectedSelector;

    error ReentrantExecute();
    error ActionInvalid(uint256 i, bytes4 action);
    error PermitOnlyFirst(uint256 i);
    error InvalidCallback();
    error CallbackNotSpent(address target);
    error ConfusedDeputy(address target);
    error InvalidPath();
    error InvalidOffset();
    error InvalidTarget(address target);
    error TokenMismatch(address permitToken, address pathToken);
    error TooMuchSlippage(IERC20 token, uint256 expected, uint256 actual);
    error AmountTooLarge(uint256 amount);

    modifier takerSubmitted() {
        if (_payer != address(0)) revert ReentrantExecute();
        _payer = msg.sender;
        _;
        _payer = address(0);
    }

    error BadConfig();

    constructor(address uniV3Factory, bytes32 uniV3InitHash) {
        if (uniV3Factory == address(0) || uniV3Factory.code.length == 0 || uniV3InitHash == bytes32(0)) {
            revert BadConfig();
        }
        UNIV3_FACTORY = uniV3Factory;
        UNIV3_INIT_HASH = uniV3InitHash;
    }

    receive() external payable {}

    // ---------------------------------------------------------------------------------------
    // Entry point
    // ---------------------------------------------------------------------------------------

    /// @return amountOut The amount of `slippage.buyToken` sent to `slippage.recipient`.
    function execute(Slippage calldata slippage, bytes[] calldata actions)
        external
        payable
        takerSubmitted
        returns (uint256 amountOut)
    {
        for (uint256 i; i < actions.length; ++i) {
            _dispatch(i, actions[i]);
        }
        return _settle(slippage);
    }

    function _dispatch(uint256 i, bytes calldata action) internal {
        bytes4 sel = bytes4(action[:4]);
        bytes calldata args = action[4:];

        if (sel == IMiniSettlerActions.TRANSFER_FROM.selector) {
            if (i != 0) revert PermitOnlyFirst(i);
            (address recipient, ISignatureTransfer.PermitTransferFrom memory permit, bytes memory sig) =
                abi.decode(args, (address, ISignatureTransfer.PermitTransferFrom, bytes));
            // `owner` is always the taker who called `execute`. Permit2 checks the signature
            // against it, so nobody can spend a signature that someone else made.
            PERMIT2.permitTransferFrom(
                permit,
                ISignatureTransfer.SignatureTransferDetails({to: recipient, requestedAmount: permit.permitted.amount}),
                _payer,
                sig
            );
        } else if (sel == IMiniSettlerActions.UNISWAPV3_VIP.selector) {
            if (i != 0) revert PermitOnlyFirst(i);
            (
                address recipient,
                ISignatureTransfer.PermitTransferFrom memory permit,
                bytes memory path,
                bytes memory sig,
                uint256 minBuyAmount
            ) = abi.decode(args, (address, ISignatureTransfer.PermitTransferFrom, bytes, bytes, uint256));
            address tokenIn = _firstToken(path);
            if (permit.permitted.token != tokenIn) revert TokenMismatch(permit.permitted.token, tokenIn);
            _uniV3Swap(recipient, path, permit.permitted.amount, abi.encode(true, tokenIn, permit, sig), minBuyAmount);
        } else if (sel == IMiniSettlerActions.UNISWAPV3.selector) {
            (address recipient, uint256 bps, bytes memory path, uint256 minBuyAmount) =
                abi.decode(args, (address, uint256, bytes, uint256));
            address tokenIn = _firstToken(path);
            uint256 amountIn = _proportion(IERC20(tokenIn).balanceOf(address(this)), bps);
            _uniV3Swap(recipient, path, amountIn, _selfPayment(tokenIn), minBuyAmount);
        } else if (sel == IMiniSettlerActions.BASIC.selector) {
            (address sellToken, uint256 bps, address target, uint256 offset, bytes memory data) =
                abi.decode(args, (address, uint256, address, uint256, bytes));
            _basic(IERC20(sellToken), bps, target, offset, data);
        } else {
            revert ActionInvalid(i, sel);
        }
    }

    // ---------------------------------------------------------------------------------------
    // Final slippage check
    // ---------------------------------------------------------------------------------------

    /// @dev Measures the settler's own balance, never the recipient's balance change: an
    ///      arbitrary call (BASIC) could make some third party pay the recipient directly in the
    ///      same transaction, which would fake a good fill. Everything checked here must pass
    ///      through the settler.
    function _settle(Slippage calldata slippage) internal returns (uint256 amountOut) {
        if (address(slippage.buyToken) == address(0)) {
            // Output was sent straight to the recipient by the actions; the per-leg
            // `minBuyAmount` checks are the only protection.
            return 0;
        }
        amountOut = slippage.buyToken.balanceOf(address(this));
        if (amountOut < slippage.minAmountOut) {
            revert TooMuchSlippage(slippage.buyToken, slippage.minAmountOut, amountOut);
        }
        if (amountOut != 0) slippage.buyToken.safeTransfer(slippage.recipient, amountOut);
    }

    // ---------------------------------------------------------------------------------------
    // UniswapV3
    // ---------------------------------------------------------------------------------------

    /// @param firstHopPayment Callback data for the first pool. It says whether to pay from the
    ///        settler's balance or from the taker's wallet through Permit2. Later hops always
    ///        pay from the settler's balance.
    function _uniV3Swap(
        address recipient,
        bytes memory path,
        uint256 amountIn,
        bytes memory firstHopPayment,
        uint256 minBuyAmount
    ) internal returns (uint256 amountOut) {
        if (path.length < ADDR + HOP || (path.length - ADDR) % HOP != 0) {
            revert InvalidPath();
        }
        uint256 hops = (path.length - ADDR) / HOP;

        bytes memory payment = firstHopPayment;
        for (uint256 h; h < hops; ++h) {
            (address tokenIn, uint24 fee, address tokenOut) = _hopAt(path, h);
            bool zeroForOne = tokenIn < tokenOut;
            address pool = _uniV3Pool(tokenIn, tokenOut, fee);
            // Intermediate output stays here, so the next pool is paid from our balance.
            address to = h == hops - 1 ? recipient : address(this);

            // forge-lint: disable-next-line(unsafe-typecast) - type(int256).max always fits
            if (amountIn > uint256(type(int256).max)) revert AmountTooLarge(amountIn);
            bytes memory ret = _setOperatorAndCall(
                pool,
                abi.encodeCall(
                    IUniswapV3Pool.swap,
                    (
                        to,
                        zeroForOne,
                        // forge-lint: disable-next-line(unsafe-typecast) - bounded by the check above
                        int256(amountIn), // positive = exact input
                        zeroForOne ? MIN_SQRT_RATIO_PLUS_ONE : MAX_SQRT_RATIO_MINUS_ONE,
                        payment
                    )
                ),
                IUniswapV3SwapCallback.uniswapV3SwapCallback.selector
            );
            (int256 amount0, int256 amount1) = abi.decode(ret, (int256, int256));
            // The pool's delta for the output token is negative (it paid out). This trusts the
            // pool's sign convention, which is fine because the pool's code is pinned by its
            // CREATE2 address.
            // forge-lint: disable-next-line(unsafe-typecast)
            amountOut = uint256(-(zeroForOne ? amount1 : amount0));

            amountIn = amountOut;
            payment = _selfPayment(tokenOut);
        }
        // Per-leg check on the amount the pool reports, not on a balance change.
        if (amountOut < minBuyAmount) revert TooMuchSlippage(IERC20(_lastToken(path)), minBuyAmount, amountOut);
    }

    function _selfPayment(address token) private pure returns (bytes memory) {
        ISignatureTransfer.PermitTransferFrom memory none;
        return abi.encode(false, token, none, "");
    }

    /// @dev pool = address(keccak256(0xff ++ factory ++ keccak256(abi.encode(token0, token1, fee)) ++ initHash))
    function _uniV3Pool(address tokenA, address tokenB, uint24 fee) internal view returns (address) {
        (address token0, address token1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        bytes32 salt = keccak256(abi.encode(token0, token1, fee));
        return address(uint160(uint256(keccak256(abi.encodePacked(hex"ff", UNIV3_FACTORY, salt, UNIV3_INIT_HASH)))));
    }

    function _uniV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes memory data) private {
        // Exactly one delta is positive: what the pool is owed. The caller was checked to be a
        // genuine pool, so we trust that convention.
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 amount = uint256(amount0Delta > 0 ? amount0Delta : amount1Delta);
        (bool fromPermit, address token, ISignatureTransfer.PermitTransferFrom memory permit, bytes memory sig) =
            abi.decode(data, (bool, address, ISignatureTransfer.PermitTransferFrom, bytes));

        if (fromPermit) {
            // No custody: Permit2 moves tokens straight from the taker's wallet to the pool.
            // Permit2 reverts if the pool asks for more than the taker signed for.
            PERMIT2.permitTransferFrom(
                permit,
                ISignatureTransfer.SignatureTransferDetails({to: msg.sender, requestedAmount: amount}),
                _payer,
                sig
            );
        } else {
            IERC20(token).safeTransfer(msg.sender, amount);
        }
    }

    // ---------------------------------------------------------------------------------------
    // Callback guard
    // ---------------------------------------------------------------------------------------

    /// @dev `target` must not come from user input. It has to be derived from trusted
    ///      factory/init code (see `_uniV3Pool`), or the guard proves nothing.
    function _setOperatorAndCall(address target, bytes memory data, bytes4 selector)
        private
        returns (bytes memory ret)
    {
        _expectedCaller = target;
        _expectedSelector = selector;

        bool ok;
        (ok, ret) = target.call(data);
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(0x20, ret), mload(ret))
            }
        }
        // The callback must actually have happened. This catches a call to a contract that
        // does not exist yet: the call succeeds against empty code and we would otherwise
        // read garbage return data.
        if (_expectedCaller != address(0)) revert CallbackNotSpent(target);
    }

    /// @dev The only way in for venue callbacks. It accepts exactly one call from the address
    ///      we are calling right now, with the selector we expect, and clears the slot
    ///      *before* running the handler so the callback cannot be reused or reentered.
    fallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != _expectedCaller || msg.sig != _expectedSelector) revert InvalidCallback();
        _expectedCaller = address(0);
        _expectedSelector = bytes4(0);

        (int256 amount0Delta, int256 amount1Delta, bytes memory cbData) = abi.decode(data[4:], (int256, int256, bytes));
        _uniV3SwapCallback(amount0Delta, amount1Delta, cbData);
        return "";
    }

    // ---------------------------------------------------------------------------------------
    // BASIC: generic venue call
    // ---------------------------------------------------------------------------------------

    function _basic(IERC20 sellToken, uint256 bps, address target, uint256 offset, bytes memory data) private {
        // An arbitrary call made *as the settler* is dangerous if the target trusts the
        // settler: Permit2 would let us spend any signature passed in `data`, and calling
        // ourselves would skip the entry point's guards.
        if (target == address(PERMIT2) || target == address(this)) revert ConfusedDeputy(target);

        uint256 amount = _proportion(sellToken.balanceOf(address(this)), bps);
        if (offset + 32 > data.length) revert InvalidOffset();
        assembly ("memory-safe") {
            mstore(add(add(data, 0x20), offset), amount)
        }
        if (address(sellToken) != target) sellToken.forceApprove(target, amount);

        (bool ok, bytes memory ret) = target.call(data);
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(0x20, ret), mload(ret))
            }
        }
        // A call to an address with no code "succeeds". Treat it as a failure.
        if (ret.length == 0 && target.code.length == 0) revert InvalidTarget(target);
        // Do not leave the target with an allowance it did not use. Skipped when the target is the
        // sell token itself (nothing was approved). Skipped on a full fill too: some tokens (BNB)
        // revert on `approve(spender, 0)`, and with nothing left there is nothing to clear. A
        // partial fill of such a token still reverts here, on purpose: leaving the allowance
        // behind would be worse. A target's own revert never reaches this line.
        // This covers only `sellToken` -> `target`. If the target is itself a token, `data` can
        // still approve anyone. See the contract notes.
        if (address(sellToken) != target && sellToken.allowance(address(this), target) != 0) {
            sellToken.forceApprove(target, 0);
        }
    }

    // ---------------------------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------------------------

    /// @dev Rounds down: never sells more than the balance. `bps > BPS` is a caller error and
    ///      gets caught downstream by the token's balance check.
    function _proportion(uint256 balance, uint256 bps) private pure returns (uint256) {
        return balance * bps / BPS;
    }

    function _firstToken(bytes memory path) private pure returns (address token) {
        if (path.length < ADDR + HOP) revert InvalidPath();
        assembly ("memory-safe") {
            token := shr(0x60, mload(add(0x20, path)))
        }
    }

    function _lastToken(bytes memory path) private pure returns (address token) {
        assembly ("memory-safe") {
            token := shr(0x60, mload(add(add(0x20, path), sub(mload(path), 0x14))))
        }
    }

    function _hopAt(bytes memory path, uint256 h) private pure returns (address tokenIn, uint24 fee, address tokenOut) {
        assembly ("memory-safe") {
            let p := add(add(0x20, path), mul(h, 23))
            tokenIn := shr(0x60, mload(p))
            fee := shr(0xe8, mload(add(0x14, p)))
            tokenOut := shr(0x60, mload(add(0x17, p)))
        }
    }
}
