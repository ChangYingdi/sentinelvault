// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MockERC20} from "./MockERC20.sol";
import {IExchange} from "./SimulatedExchange.sol";

/// @notice Minimal Uniswap-V2-style router interface (HSKSwap is a V2-style DEX).
interface IV2Router {
    function swapExactTokensForTokens(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external returns (uint256[] memory amounts);

    function getAmountsOut(uint256 amountIn, address[] calldata path)
        external
        view
        returns (uint256[] memory amounts);
}

/// @notice REAL-DEX ADAPTER: executes RiskVault trades on an HSKSwap
///         (Uniswap-V2-style) pool. Implements the same IExchange interface as
///         SimulatedExchange, so switching from the simulated venue to the
///         real DEX is a single owner call: vault.setExchange(adapter).
/// @dev Slippage guard: the vault passes the feed price; the adapter refuses
///      to fill worse than `maxSlippageBps` away from that price by setting
///      amountOutMin accordingly. The `price` argument is ignored for path
///      construction (the pool prices the trade) and used only for the guard.
contract HskSwapAdapter is IExchange {
    IV2Router public immutable router;
    MockERC20 public immutable quoteToken;
    MockERC20 public immutable baseToken;
    uint256 public maxSlippageBps;
    address public owner;

    constructor(address _router, address _quote, address _base, uint256 _maxSlippageBps) {
        require(_maxSlippageBps <= 5_000, "HskSwapAdapter: slippage");
        router = IV2Router(_router);
        quoteToken = MockERC20(_quote);
        baseToken = MockERC20(_base);
        maxSlippageBps = _maxSlippageBps;
        owner = msg.sender;
    }

    function setMaxSlippageBps(uint256 bps) external {
        require(msg.sender == owner, "HskSwapAdapter: not owner");
        require(bps <= 5_000, "HskSwapAdapter: slippage");
        maxSlippageBps = bps;
    }

    function swapQuoteForBase(address vault, uint256 quoteIn, uint256 price) external override returns (uint256 baseOut) {
        quoteToken.transferFrom(vault, address(this), quoteIn);
        quoteToken.approve(address(router), quoteIn);
        uint256 expected = (quoteIn * 1e18) / price;
        uint256 minOut = (expected * (10_000 - maxSlippageBps)) / 10_000;
        address[] memory path = new address[](2);
        path[0] = address(quoteToken);
        path[1] = address(baseToken);
        uint256[] memory amounts = router.swapExactTokensForTokens(quoteIn, minOut, path, vault, block.timestamp + 600);
        baseOut = amounts[amounts.length - 1];
    }

    function swapBaseForQuote(address vault, uint256 baseIn, uint256 price) external override returns (uint256 quoteOut) {
        baseToken.transferFrom(vault, address(this), baseIn);
        baseToken.approve(address(router), baseIn);
        uint256 expected = (baseIn * price) / 1e18;
        uint256 minOut = (expected * (10_000 - maxSlippageBps)) / 10_000;
        address[] memory path = new address[](2);
        path[0] = address(baseToken);
        path[1] = address(quoteToken);
        uint256[] memory amounts = router.swapExactTokensForTokens(baseIn, minOut, path, vault, block.timestamp + 600);
        quoteOut = amounts[amounts.length - 1];
    }
}
