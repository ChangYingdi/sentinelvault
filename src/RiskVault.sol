// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MockERC20} from "./MockERC20.sol";
import {IPriceFeed} from "./MockPriceFeed.sol";
import {IExchange} from "./SimulatedExchange.sol";

/// @title RiskVault — on-chain risk firewall for an autonomous trading agent
/// @notice The vault custodies the funds. The authorized agent may *request*
///         trades, but every trade is validated against hard risk rules that
///         live in this contract and cannot be bypassed by the agent:
///           1. Max single-trade size (quote notional cap)
///           2. Daily loss limit (mark-to-market vs. day-start equity)
///           3. Max drawdown stop (vs. peak equity)
///           4. Circuit breaker (manual trip by owner/agent, auto-trip on breach)
///           5. Trade cooldown (frequency throttle)
///           6. Stale-price rejection (feed freshness)
///         If a limit is breached, the vault halts itself; only the owner can
///         reset it. Risk parameters are owner-only and every change is an
///         on-chain event — this is what the conversational UI writes to.
contract RiskVault {
    // ---------- roles ----------
    address public owner;
    address public agent;

    // ---------- assets / venue / feed ----------
    MockERC20 public immutable quoteToken;
    MockERC20 public immutable baseToken;
    IPriceFeed public priceFeed;
    IExchange public exchange;

    // ---------- risk parameters (owner-tunable, on-chain) ----------
    struct RiskParams {
        uint256 maxTradeQuote;    // max notional per single trade, in quote wei
        uint256 dailyLossBps;     // max daily loss vs day-start equity, bps (300 = 3%)
        uint256 maxDrawdownBps;   // max drawdown vs peak equity, bps (800 = 8%)
        uint256 cooldownSec;      // min seconds between trades
        uint256 maxPriceAgeSec;   // max feed staleness tolerated
    }
    RiskParams public params;

    // ---------- risk state ----------
    uint256 public peakEquity;     // highest equity ever marked (quote wei)
    uint256 public dayStartEquity; // equity at start of current UTC day
    uint256 public currentDay;     // block.timestamp / 86400
    uint256 public lastTradeAt;
    bool public halted;
    string public haltReason;
    uint256 public tradeCount;
    uint256 public rejectedCount;  // pre-flight rejections observed via pokeRisk/checkTrade are off-chain; this counts on-chain reverts paths that trip the halt

    // ---------- events (the agent's on-chain audit log) ----------
    event Deposited(address indexed from, address token, uint256 amount);
    event Withdrawn(address indexed to, address token, uint256 amount);
    event AgentUpdated(address indexed oldAgent, address indexed newAgent);
    event ParamsUpdated(uint256 maxTradeQuote, uint256 dailyLossBps, uint256 maxDrawdownBps, uint256 cooldownSec, uint256 maxPriceAgeSec);
    event TradeExecuted(bool isBuy, uint256 quoteAmount, uint256 baseAmount, uint256 price, uint256 equityAfter);
    event RiskHalted(string reason, uint256 equity, uint256 peakEquity);
    event CircuitBreakerReset(uint256 equity);
    event ExchangeUpdated(address indexed oldExchange, address indexed newExchange);
    event FeedUpdated(address indexed oldFeed, address indexed newFeed);

    // ---------- errors ----------
    error NotOwner();
    error NotAgent();
    error Halted();
    error ZeroAmount();
    error TradeTooLarge(uint256 amount, uint256 cap);
    error CooldownActive(uint256 nextAllowedAt);
    error StalePrice(uint256 updatedAt, uint256 maxAge);
    error InsufficientQuote(uint256 have, uint256 want);
    error InsufficientBase(uint256 have, uint256 want);
    error BadBps(uint256 bps);

    uint256 private _lock;
    modifier nonReentrant() {
        require(_lock == 0, "RiskVault: reentrant");
        _lock = 1;
        _;
        _lock = 0;
    }
    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }
    modifier onlyAgent() {
        if (msg.sender != agent) revert NotAgent();
        _;
    }

    constructor(
        address _quote,
        address _base,
        address _feed,
        address _exchange,
        address _agent,
        RiskParams memory _params
    ) {
        owner = msg.sender;
        quoteToken = MockERC20(_quote);
        baseToken = MockERC20(_base);
        priceFeed = IPriceFeed(_feed);
        exchange = IExchange(_exchange);
        agent = _agent;
        _validateParams(_params);
        params = _params;
        currentDay = block.timestamp / 1 days;
        emit AgentUpdated(address(0), _agent);
        emit ParamsUpdated(_params.maxTradeQuote, _params.dailyLossBps, _params.maxDrawdownBps, _params.cooldownSec, _params.maxPriceAgeSec);
    }

    // ================= views =================

    /// @notice Current mark-to-market equity in quote wei at the feed price.
    function equity() public view returns (uint256) {
        uint256 p = priceFeed.price();
        return _equityAt(p);
    }

    function _equityAt(uint256 p) internal view returns (uint256) {
        uint256 q = quoteToken.balanceOf(address(this));
        uint256 b = baseToken.balanceOf(address(this));
        return q + (b * p) / 1e18;
    }

    /// @notice Unrealized+realized PnL for the current day, signed, quote wei.
    function dailyPnl() public view returns (int256) {
        return int256(equity()) - int256(dayStartEquity);
    }

    /// @notice Pre-flight check used by the agent before sending a trade.
    /// @return ok whether the vault would accept the trade right now
    /// @return reason machine-readable rejection reason when ok == false
    function checkTrade(bool isBuy, uint256 quoteAmount) public view returns (bool ok, string memory reason) {
        if (halted) return (false, "HALTED");
        if (quoteAmount == 0) return (false, "ZERO_AMOUNT");
        if (quoteAmount > params.maxTradeQuote) return (false, "EXCEEDS_MAX_TRADE");
        if (block.timestamp < lastTradeAt + params.cooldownSec) return (false, "COOLDOWN");
        if (block.timestamp - priceFeed.updatedAt() > params.maxPriceAgeSec) return (false, "STALE_PRICE");
        uint256 p = priceFeed.price();
        if (p == 0) return (false, "NO_PRICE");
        if (isBuy) {
            if (quoteToken.balanceOf(address(this)) < quoteAmount) return (false, "INSUFFICIENT_QUOTE");
        } else {
            uint256 baseNeeded = (quoteAmount * 1e18) / p;
            if (baseToken.balanceOf(address(this)) < baseNeeded) return (false, "INSUFFICIENT_BASE");
        }
        // breach check at current marks
        (bool breached,) = _breachStatus(_equityAt(p));
        if (breached) return (false, "RISK_BREACH");
        return (true, "");
    }

    // ================= funding =================

    function depositQuote(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        quoteToken.transferFrom(msg.sender, address(this), amount);
        _afterBalanceChange();
        emit Deposited(msg.sender, address(quoteToken), amount);
    }

    function depositBase(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        baseToken.transferFrom(msg.sender, address(this), amount);
        _afterBalanceChange();
        emit Deposited(msg.sender, address(baseToken), amount);
    }

    /// @notice Owner-only withdrawal. Re-baselines risk anchors so a
    ///         withdrawal can never masquerade as a "loss" and trip the vault.
    function withdraw(address token, uint256 amount) external onlyOwner nonReentrant {
        if (amount == 0) revert ZeroAmount();
        MockERC20(token).transfer(owner, amount);
        uint256 eq = equity();
        dayStartEquity = eq;
        peakEquity = eq;
        currentDay = block.timestamp / 1 days;
        emit Withdrawn(owner, token, amount);
    }

    // ================= trading =================

    /// @notice The ONLY way the agent can move funds. All risk rules enforced here.
    /// @param isBuy true: spend quoteAmount of quote to buy base. false: sell base worth quoteAmount of quote.
    /// @return baseAmount base tokens bought (buy) or sold (sell)
    function executeTrade(bool isBuy, uint256 quoteAmount) external onlyAgent nonReentrant returns (uint256 baseAmount) {
        if (halted) revert Halted();
        if (quoteAmount == 0) revert ZeroAmount();
        if (quoteAmount > params.maxTradeQuote) revert TradeTooLarge(quoteAmount, params.maxTradeQuote);
        uint256 nextAllowed = lastTradeAt + params.cooldownSec;
        if (block.timestamp < nextAllowed) revert CooldownActive(nextAllowed);

        uint256 updatedAt = priceFeed.updatedAt();
        if (block.timestamp - updatedAt > params.maxPriceAgeSec) revert StalePrice(updatedAt, params.maxPriceAgeSec);
        uint256 p = priceFeed.price();
        require(p > 0, "RiskVault: no price");

        _rollDay(_equityAt(p));

        // Pre-trade breach check: if the market already moved us through a
        // limit, halt instead of trading.
        uint256 eqPre = _equityAt(p);
        (bool breached, string memory reason) = _breachStatus(eqPre);
        if (breached) {
            _trip(reason, eqPre);
            revert Halted();
        }

        if (isBuy) {
            uint256 have = quoteToken.balanceOf(address(this));
            if (have < quoteAmount) revert InsufficientQuote(have, quoteAmount);
            quoteToken.approve(address(exchange), quoteAmount);
            baseAmount = exchange.swapQuoteForBase(address(this), quoteAmount, p);
        } else {
            baseAmount = (quoteAmount * 1e18) / p;
            uint256 haveB = baseToken.balanceOf(address(this));
            if (haveB < baseAmount) revert InsufficientBase(haveB, baseAmount);
            baseToken.approve(address(exchange), baseAmount);
            exchange.swapBaseForQuote(address(this), baseAmount, p);
        }

        lastTradeAt = block.timestamp;
        tradeCount += 1;

        uint256 eq = _equityAt(p);
        if (eq > peakEquity) peakEquity = eq;

        emit TradeExecuted(isBuy, quoteAmount, baseAmount, p, eq);

        // Post-trade: a fill at a crashing price can itself complete a breach.
        (bool postBreached, string memory postReason) = _breachStatus(eq);
        if (postBreached) _trip(postReason, eq);
    }

    /// @notice Keeper/agent heartbeat: re-mark equity, roll the day, update the
    ///         peak, and auto-halt if a limit is breached. Permissionless —
    ///         anyone can force the vault to notice a breach.
    function pokeRisk() external {
        uint256 p = priceFeed.price();
        if (p == 0) return;
        uint256 eq = _equityAt(p);
        _rollDay(eq);
        if (eq > peakEquity) peakEquity = eq;
        if (!halted) {
            (bool breached, string memory reason) = _breachStatus(eq);
            if (breached) _trip(reason, eq);
        }
    }

    // ================= circuit breaker =================

    /// @notice Owner or agent can trip the breaker (agent self-protection).
    function tripCircuitBreaker(string calldata reason) external {
        if (msg.sender != owner && msg.sender != agent) revert NotAgent();
        _trip(reason, equity());
    }

    /// @notice Only the owner can restart a halted vault. Re-baselines the
    ///         daily anchor and the drawdown peak to current equity so the
    ///         vault does not instantly re-halt on the same marks.
    function resetCircuitBreaker() external onlyOwner {
        uint256 eq = equity();
        halted = false;
        haltReason = "";
        dayStartEquity = eq;
        peakEquity = eq;
        currentDay = block.timestamp / 1 days;
        emit CircuitBreakerReset(eq);
    }

    // ================= admin =================

    function setAgent(address newAgent) external onlyOwner {
        emit AgentUpdated(agent, newAgent);
        agent = newAgent;
    }

    function setExchange(address newExchange) external onlyOwner {
        emit ExchangeUpdated(address(exchange), newExchange);
        exchange = IExchange(newExchange);
    }

    function setFeed(address newFeed) external onlyOwner {
        emit FeedUpdated(address(priceFeed), newFeed);
        priceFeed = IPriceFeed(newFeed);
    }

    /// @notice Owner-only risk parameter update — this is the on-chain target of
    ///         the conversational UI ("set max trade to 50", "把日亏损改成 2%").
    function updateParams(RiskParams calldata newParams) external onlyOwner {
        _validateParams(newParams);
        params = newParams;
        emit ParamsUpdated(newParams.maxTradeQuote, newParams.dailyLossBps, newParams.maxDrawdownBps, newParams.cooldownSec, newParams.maxPriceAgeSec);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        owner = newOwner;
    }

    // ================= internals =================

    function _validateParams(RiskParams memory p) internal pure {
        if (p.dailyLossBps == 0 || p.dailyLossBps > 10_000) revert BadBps(p.dailyLossBps);
        if (p.maxDrawdownBps == 0 || p.maxDrawdownBps > 10_000) revert BadBps(p.maxDrawdownBps);
        require(p.maxTradeQuote > 0, "RiskVault: cap zero");
    }

    function _rollDay(uint256 eq) internal {
        uint256 today = block.timestamp / 1 days;
        if (today != currentDay) {
            currentDay = today;
            dayStartEquity = eq;
            if (eq > peakEquity) peakEquity = eq;
        }
        if (dayStartEquity == 0 && eq > 0) dayStartEquity = eq;
        if (peakEquity == 0 && eq > 0) peakEquity = eq;
    }

    function _afterBalanceChange() internal {
        uint256 eq = equity();
        _rollDay(eq);
        if (eq > peakEquity) peakEquity = eq;
    }

    /// @dev Breach = daily loss beyond limit OR drawdown beyond limit.
    function _breachStatus(uint256 eq) internal view returns (bool breached, string memory reason) {
        if (dayStartEquity > 0 && eq < dayStartEquity) {
            uint256 loss = dayStartEquity - eq;
            if (loss * 10_000 > dayStartEquity * params.dailyLossBps) {
                return (true, "DAILY_LOSS_LIMIT");
            }
        }
        if (peakEquity > 0 && eq < peakEquity) {
            uint256 dd = peakEquity - eq;
            if (dd * 10_000 > peakEquity * params.maxDrawdownBps) {
                return (true, "MAX_DRAWDOWN");
            }
        }
        return (false, "");
    }

    function _trip(string memory reason, uint256 eq) internal {
        if (halted) return;
        halted = true;
        haltReason = reason;
        rejectedCount += 1;
        emit RiskHalted(reason, eq, peakEquity);
    }
}
