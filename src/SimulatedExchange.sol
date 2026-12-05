// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MockERC20} from "./MockERC20.sol";

/// @notice Execution venue interface. RiskVault only ever talks to a venue
///         through this interface, so the venue can be swapped without
///         touching any risk logic.
interface IExchange {
    /// @notice Swap quote -> base at the given feed price.
    /// @return baseOut net base amount delivered (after venue fee)
    function swapQuoteForBase(address vault, uint256 quoteIn, uint256 price) external returns (uint256 baseOut);
    /// @notice Swap base -> quote at the given feed price.
    /// @return quoteOut net quote amount delivered (after venue fee)
    function swapBaseForQuote(address vault, uint256 baseIn, uint256 price) external returns (uint256 quoteOut);
}

/// @notice SIMULATED EXCHANGE for testnet/local demos.
/// @dev HSKSwap on HSK Chain testnet (chainId 133) has no liquid pool for our
///      mock pair, so demos settle against this contract at the feed price.
///      It holds its own inventory of both tokens and charges a configurable
///      fee in basis points. Production path: HskSwapAdapter (same IExchange
///      interface, Uniswap-V2-style router) — see HskSwapAdapter.sol (same directory).
contract SimulatedExchange is IExchange {
    MockERC20 public immutable quoteToken;
    MockERC20 public immutable baseToken;
    uint256 public feeBps; // e.g. 10 = 0.10%
    address public owner;

    event VenueTrade(address indexed vault, bool isBuy, uint256 amountIn, uint256 amountOut, uint256 price);

    constructor(address _quote, address _base, uint256 _feeBps) {
        quoteToken = MockERC20(_quote);
        baseToken = MockERC20(_base);
        feeBps = _feeBps;
        owner = msg.sender;
    }

    function setFeeBps(uint256 _feeBps) external {
        require(msg.sender == owner, "SimExchange: not owner");
        require(_feeBps <= 500, "SimExchange: fee too high");
        feeBps = _feeBps;
    }

    function swapQuoteForBase(address vault, uint256 quoteIn, uint256 price) external override returns (uint256 baseOut) {
        require(quoteIn > 0 && price > 0, "SimExchange: bad input");
        quoteToken.transferFrom(vault, address(this), quoteIn);
        uint256 gross = (quoteIn * 1e18) / price;
        baseOut = (gross * (10_000 - feeBps)) / 10_000;
        require(baseToken.balanceOf(address(this)) >= baseOut, "SimExchange: no base inventory");
        baseToken.transfer(vault, baseOut);
        emit VenueTrade(vault, true, quoteIn, baseOut, price);
    }

    function swapBaseForQuote(address vault, uint256 baseIn, uint256 price) external override returns (uint256 quoteOut) {
        require(baseIn > 0 && price > 0, "SimExchange: bad input");
        baseToken.transferFrom(vault, address(this), baseIn);
        uint256 gross = (baseIn * price) / 1e18;
        quoteOut = (gross * (10_000 - feeBps)) / 10_000;
        require(quoteToken.balanceOf(address(this)) >= quoteOut, "SimExchange: no quote inventory");
        quoteToken.transfer(vault, quoteOut);
        emit VenueTrade(vault, false, baseIn, quoteOut, price);
    }
}
