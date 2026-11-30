// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MockERC20} from "../src/MockERC20.sol";
import {MockPriceFeed} from "../src/MockPriceFeed.sol";
import {SimulatedExchange} from "../src/SimulatedExchange.sol";
import {RiskVault} from "../src/RiskVault.sol";
import {HskSwapAdapter, IV2Router} from "../src/HskSwapAdapter.sol";

// Minimal cheatcode interface (avoids a forge-std dependency).
interface Vm {
    function warp(uint256 newTimestamp) external;
    function prank(address msgSender) external;
    function expectRevert(bytes calldata revertData) external;
    function expectRevert() external;
}

/// @dev Fixed-rate V2-style router used to prove the HskSwapAdapter path.
contract MockV2Router is IV2Router {
    uint256 public rate; // quote per base, 1e18 scaled
    MockERC20 public tokenA;
    MockERC20 public tokenB;

    constructor(address _a, address _b, uint256 _rate) {
        tokenA = MockERC20(_a);
        tokenB = MockERC20(_b);
        rate = _rate;
    }

    function swapExactTokensForTokens(uint256 amountIn, uint256 amountOutMin, address[] calldata path, address to, uint256)
        external
        override
        returns (uint256[] memory amounts)
    {
        MockERC20 inT = MockERC20(path[0]);
        MockERC20 outT = MockERC20(path[1]);
        inT.transferFrom(msg.sender, address(this), amountIn);
        uint256 out;
        if (path[0] == address(tokenA)) {
            out = (amountIn * 1e18) / rate; // A(quote) -> B(base)
        } else {
            out = (amountIn * rate) / 1e18; // B(base) -> A(quote)
        }
        require(out >= amountOutMin, "MockRouter: slippage");
        outT.transfer(to, out);
        amounts = new uint256[](2);
        amounts[0] = amountIn;
        amounts[1] = out;
    }

    function getAmountsOut(uint256 amountIn, address[] calldata path) external view override returns (uint256[] memory amounts) {
        amounts = new uint256[](2);
        amounts[0] = amountIn;
        amounts[1] = path[0] == address(tokenA) ? (amountIn * 1e18) / rate : (amountIn * rate) / 1e18;
    }
}

contract RiskVaultTest {
    Vm constant vm = Vm(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);

    address internal agent = address(0xA11CE);
    address internal stranger = address(0xB0B);

    MockERC20 internal quote;
    MockERC20 internal base;
    MockPriceFeed internal feed;
    SimulatedExchange internal exchange;
    RiskVault internal vault;

    uint256 internal constant PRICE = 100e18; // 1 BASE = 100 QUOTE

    // ---------- tiny assert helpers ----------
    function assertTrue(bool c, string memory m) internal pure {
        if (!c) revert(m);
    }
    function assertEq(uint256 a, uint256 b, string memory m) internal pure {
        if (a != b) revert(m);
    }
    function assertEq(string memory a, string memory b, string memory m) internal pure {
        if (keccak256(bytes(a)) != keccak256(bytes(b))) revert(m);
    }
    function assertGt(uint256 a, uint256 b, string memory m) internal pure {
        if (!(a > b)) revert(m);
    }
    function assertLt(uint256 a, uint256 b, string memory m) internal pure {
        if (!(a < b)) revert(m);
    }
    function assertApprox(uint256 a, uint256 b, uint256 tolBps, string memory m) internal pure {
        uint256 diff = a > b ? a - b : b - a;
        if (diff * 10_000 > b * tolBps) revert(m);
    }

    function setUp() public {
        // Foundry starts at timestamp 1, which would make the vault's
        // lastTradeAt=0 + cooldown look "active". Start at a realistic time.
        vm.warp(1_700_000_000);
        quote = new MockERC20("Sentinel USD", "sUSD");
        base = new MockERC20("Sentinel Asset", "sAST");
        feed = new MockPriceFeed(PRICE);
        exchange = new SimulatedExchange(address(quote), address(base), 10); // 0.10% fee

        RiskVault.RiskParams memory p = RiskVault.RiskParams({
            maxTradeQuote: 1_000e18,
            dailyLossBps: 300,      // 3%
            maxDrawdownBps: 800,    // 8%
            cooldownSec: 60,
            maxPriceAgeSec: 3600
        });
        vault = new RiskVault(address(quote), address(base), address(feed), address(exchange), agent, p);

        // Fund the venue inventory.
        quote.mint(address(exchange), 10_000_000e18);
        base.mint(address(exchange), 1_000_000e18);

        // Fund the vault with 100,000 quote.
        quote.mint(address(this), 100_000e18);
        quote.approve(address(vault), 100_000e18);
        vault.depositQuote(100_000e18);
    }

    // ---------- funding / accounting ----------
    function testDepositAndEquity() public {
        assertEq(quote.balanceOf(address(vault)), 100_000e18, "vault quote balance");
        assertEq(vault.equity(), 100_000e18, "equity equals deposit at flat price");
        assertEq(vault.dayStartEquity(), 100_000e18, "day anchor set");
        assertEq(vault.peakEquity(), 100_000e18, "peak set");
    }

    function testWithdrawRebaselines() public {
        vault.withdraw(address(quote), 40_000e18);
        assertEq(vault.equity(), 60_000e18, "equity after withdraw");
        assertEq(vault.dayStartEquity(), 60_000e18, "anchor reset after withdraw");
        assertTrue(!vault.halted(), "withdrawal must not trip the vault");
    }

    function testStrangerCannotWithdraw() public {
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(RiskVault.NotOwner.selector));
        vault.withdraw(address(quote), 1e18);
    }

    // ---------- happy-path trading ----------
    function testBuyHappyPath() public {
        vm.prank(agent);
        uint256 baseOut = vault.executeTrade(true, 500e18);
        assertGt(baseOut, 0, "buy returns base");
        assertEq(quote.balanceOf(address(vault)), 99_500e18, "quote spent");
        assertEq(base.balanceOf(address(vault)), baseOut, "base received");
        // Equity roughly preserved, minus the 0.10% venue fee.
        assertApprox(vault.equity(), 100_000e18, 30, "equity ~preserved after buy");
        assertEq(vault.tradeCount(), 1, "trade counted");
    }

    function testSellHappyPath() public {
        vm.prank(agent);
        vault.executeTrade(true, 500e18);
        vm.warp(block.timestamp + 61);
        vm.prank(agent);
        vault.executeTrade(false, 490e18); // sell slightly less than bought (venue fee took 0.1%)
        assertLt(base.balanceOf(address(vault)), 1e17, "base nearly sold off (0.095 left)");
        assertApprox(vault.equity(), 100_000e18, 50, "round trip loses only fees");
    }

    // ---------- hard risk rules ----------
    function testRejectTradeTooLarge() public {
        (bool ok, string memory reason) = vault.checkTrade(true, 1_001e18);
        assertTrue(!ok, "checkTrade must reject oversized");
        assertEq(reason, "EXCEEDS_MAX_TRADE", "reason string");
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(RiskVault.TradeTooLarge.selector, 1_001e18, 1_000e18));
        vault.executeTrade(true, 1_001e18);
    }

    function testCooldownEnforced() public {
        vm.prank(agent);
        vault.executeTrade(true, 100e18);
        vm.prank(agent);
        vm.expectRevert(); // CooldownActive
        vault.executeTrade(true, 100e18);
        vm.warp(block.timestamp + 61);
        vm.prank(agent);
        vault.executeTrade(true, 100e18); // succeeds after cooldown
        assertEq(vault.tradeCount(), 2, "two trades after warp");
    }

    function testOnlyAgentCanTrade() public {
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(RiskVault.NotAgent.selector));
        vault.executeTrade(true, 100e18);
        // Even the owner cannot trade — only the agent key can.
        vm.expectRevert(abi.encodeWithSelector(RiskVault.NotAgent.selector));
        vault.executeTrade(true, 100e18);
    }

    function testStalePriceRejected() public {
        vm.warp(block.timestamp + 3601); // feed untouched for > maxPriceAgeSec
        (bool ok, string memory reason) = vault.checkTrade(true, 100e18);
        assertTrue(!ok, "stale price must reject");
        assertEq(reason, "STALE_PRICE", "stale reason");
        vm.prank(agent);
        vm.expectRevert(); // StalePrice
        vault.executeTrade(true, 100e18);
    }

    function testInsufficientFunds() public {
        // Sell more base than the vault holds.
        (bool ok, string memory reason) = vault.checkTrade(false, 500e18);
        assertTrue(!ok, "sell without base must reject");
        assertEq(reason, "INSUFFICIENT_BASE", "insufficient base reason");
    }

    // ---------- loss limits / auto-halt ----------
    function testDailyLossAutoHaltDeep() public {
        // Build a large position across multiple capped trades at price 100.
        for (uint256 i = 0; i < 20; i++) {
            vm.prank(agent);
            vault.executeTrade(true, 1_000e18);
            vm.warp(block.timestamp + 61);
            feed.setPrice(PRICE); // keep feed fresh
        }
        // ~200 BASE held, ~80,000 quote left. Crash 20% → equity ≈ 80,000 + 200*80 = 96,000 → loss 4% > 3%.
        feed.setPrice(80e18);
        vault.pokeRisk();
        assertTrue(vault.halted(), "daily loss limit must auto-halt");
        assertEq(vault.haltReason(), "DAILY_LOSS_LIMIT", "halt reason");
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(RiskVault.Halted.selector));
        vault.executeTrade(true, 100e18);
    }

    function testDrawdownAutoHalt() public {
        // Isolate drawdown: daily loss limit set to 100% (can never breach).
        RiskVault.RiskParams memory p = RiskVault.RiskParams({
            maxTradeQuote: 1_000e18, dailyLossBps: 10_000, maxDrawdownBps: 500, cooldownSec: 0, maxPriceAgeSec: 3600
        });
        vault.updateParams(p);
        vm.prank(agent);
        vault.executeTrade(true, 1_000e18); // 10 BASE
        feed.setPrice(150e18); // equity up: 99,000 + ~1,498 = ~100,498 → new peak
        vault.pokeRisk();
        assertApprox(vault.peakEquity(), 100_500e18, 50, "peak tracked");
        feed.setPrice(90e18); // equity = 99,000 + 900 = 99,900 → dd = 600/100,500 ≈ 0.6% < 5%: no halt
        vault.pokeRisk();
        assertTrue(!vault.halted(), "small dip must not halt");
        // Grow position then crash through 5% drawdown.
        vm.prank(agent);
        vault.executeTrade(true, 1_000e18);
        feed.setPrice(60e18); // holdings ~21 BASE → equity = 98,000 + 1,260 = 99,260; dd vs peak 100,500 = 1.2%... need bigger
        vault.pokeRisk();
        // Force a decisive drawdown: raise peak with a price spike while holding, then dump.
        feed.setPrice(300e18);
        vault.pokeRisk(); // peak = 98,000 + 21*300 = 104,300
        feed.setPrice(100e18); // equity = 98,000 + 2,100 = 100,100 → dd = 4,200/104,300 ≈ 4.0% < 5%
        vault.pokeRisk();
        assertTrue(!vault.halted(), "4% dd under 5% limit");
        feed.setPrice(80e18); // equity = 98,000 + 1,680 = 99,680 → dd = 4,620/104,300 ≈ 4.4%
        vault.pokeRisk();
        feed.setPrice(40e18); // equity = 98,000 + ~844 = ~98,844 → dd ≈ 5.3% > 5%
        vault.pokeRisk();
        assertTrue(vault.halted(), "drawdown beyond limit must halt");
        assertEq(vault.haltReason(), "MAX_DRAWDOWN", "drawdown reason");
    }

    function testDayRolloverResetsAnchor() public {
        vm.prank(agent);
        vault.executeTrade(true, 1_000e18);
        feed.setPrice(97e18); // small loss, under limits
        vault.pokeRisk();
        uint256 anchorBefore = vault.dayStartEquity();
        vm.warp(block.timestamp + 1 days + 1);
        feed.setPrice(97e18); // refresh feed
        vault.pokeRisk();
        assertTrue(vault.dayStartEquity() != anchorBefore, "anchor rolls to next day equity");
        assertEq(vault.dayStartEquity(), vault.equity(), "new anchor equals current equity");
        assertTrue(!vault.halted(), "rollover clears daily-loss pressure");
    }

    function testDrawdownPersistsAcrossDays() public {
        // Build ~200 BASE of exposure on day 1.
        for (uint256 i = 0; i < 20; i++) {
            vm.prank(agent);
            vault.executeTrade(true, 1_000e18);
            vm.warp(block.timestamp + 61);
            feed.setPrice(PRICE);
        }
        // Day 2: the daily anchor rolls to current equity on the next poke,
        // wiping daily-loss pressure — but the drawdown rule must still bite.
        vm.warp(block.timestamp + 1 days);
        feed.setPrice(85e18);
        vault.pokeRisk();
        assertTrue(!vault.halted(), "3% off peak is within the 8% drawdown limit");
        // Owner relaxes the daily limit to isolate the drawdown rule.
        RiskVault.RiskParams memory p = RiskVault.RiskParams({
            maxTradeQuote: 1_000e18, dailyLossBps: 10_000, maxDrawdownBps: 800, cooldownSec: 60, maxPriceAgeSec: 3600
        });
        vault.updateParams(p);
        feed.setPrice(60e18); // equity ≈ 80,000 + 199.8*60 ≈ 91,988 → dd ≈ 8.0%+ vs 100,000 peak
        vault.pokeRisk();
        assertTrue(vault.halted(), "drawdown rule survives the day rollover");
        assertEq(vault.haltReason(), "MAX_DRAWDOWN", "cross-day halt is drawdown, not daily loss");
    }

    // ---------- circuit breaker ----------
    function testManualCircuitBreaker() public {
        vm.prank(agent);
        vault.tripCircuitBreaker("AGENT_SELF_PROTECT");
        assertTrue(vault.halted(), "agent can trip");
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(RiskVault.Halted.selector));
        vault.executeTrade(true, 100e18);
        // Stranger cannot reset.
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(RiskVault.NotOwner.selector));
        vault.resetCircuitBreaker();
        // Owner resets; trading resumes.
        vault.resetCircuitBreaker();
        assertTrue(!vault.halted(), "owner reset clears halt");
        vm.prank(agent);
        vault.executeTrade(true, 100e18);
        assertEq(vault.tradeCount(), 1, "trade after reset");
    }

    function testStrangerCannotTrip() public {
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(RiskVault.NotAgent.selector));
        vault.tripCircuitBreaker("HOSTILE");
    }

    // ---------- parameter governance ----------
    function testOnlyOwnerUpdatesParams() public {
        RiskVault.RiskParams memory p = RiskVault.RiskParams({
            maxTradeQuote: 5_000e18, dailyLossBps: 300, maxDrawdownBps: 800, cooldownSec: 60, maxPriceAgeSec: 3600
        });
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(RiskVault.NotOwner.selector));
        vault.updateParams(p);
        vault.updateParams(p); // owner succeeds
        // The previously-rejected oversized trade now fits the cap.
        vm.prank(agent);
        vault.executeTrade(true, 2_000e18);
        assertEq(vault.tradeCount(), 1, "trade under raised cap");
    }

    function testBadParamsRejected() public {
        RiskVault.RiskParams memory p = RiskVault.RiskParams({
            maxTradeQuote: 1_000e18, dailyLossBps: 0, maxDrawdownBps: 800, cooldownSec: 60, maxPriceAgeSec: 3600
        });
        vm.expectRevert(abi.encodeWithSelector(RiskVault.BadBps.selector, 0));
        vault.updateParams(p);
    }

    // ---------- real-DEX adapter path ----------
    function testHskSwapAdapterPath() public {
        MockV2Router router = new MockV2Router(address(quote), address(base), PRICE);
        quote.mint(address(router), 10_000_000e18);
        base.mint(address(router), 1_000_000e18);
        HskSwapAdapter adapter = new HskSwapAdapter(address(router), address(quote), address(base), 100); // 1% slippage guard
        vault.setExchange(address(adapter));
        vm.prank(agent);
        uint256 out = vault.executeTrade(true, 500e18);
        assertEq(out, 5e18, "adapter buy at router rate");
        assertEq(base.balanceOf(address(vault)), 5e18, "vault received base via adapter");
    }
}
