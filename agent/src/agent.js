'use strict';
/**
 * SentinelVault trading agent.
 *
 * Strategy (deterministic rules, no LLM in the trading loop):
 *   - Momentum: fast SMA crosses above slow SMA  -> buy
 *   - Mean reversion: price dips >3% below slow SMA -> buy the dip
 *   - Exit: fast SMA crosses below slow SMA, or price falls >5% under the
 *     average entry (position-level stop-loss) -> sell
 * Every order is pre-flighted with RiskVault.checkTrade and then executed via
 * RiskVault.executeTrade — the vault re-validates on-chain and can reject or
 * halt. The agent physically cannot move funds outside those rules: it holds
 * no token approvals and no custody, only the agent role in the vault.
 */
const { ethers } = require('ethers');
const { parseCommand } = require('./nl');

const fmt = (bn) => Number(ethers.formatUnits(bn, 18));
const sma = (arr, n) => (arr.length < n ? null : arr.slice(-n).reduce((a, b) => a + b, 0) / n);

// Explicit gas limits: eth_estimateGas can under-estimate state-dependent
// calls (e.g. pokeRisk's peak-equity SSTORE path) when the state moves
// between estimation and inclusion — observed as an out-of-gas revert on
// anvil during replay. Fixed, generous limits make the agent robust on any
// EVM chain, at testnet-trivial cost.
const GAS = { setPrice: 120_000, pokeRisk: 300_000, trade: 800_000, admin: 300_000 };

class TradingAgent {
  constructor({ vault, feed, quote, base, agentSigner, keeperSigner, ownerSigner, logger, riskPct = 0.01, maxExposure = 0.3, exits = true }) {
    this.vault = vault;               // connected to agentSigner for trades
    this.vaultOwner = ownerSigner ? vault.connect(ownerSigner) : vault;
    this.feed = feed.connect(keeperSigner); // keeper pushes simulated prices
    this.quote = quote;
    this.base = base;
    this.agentSigner = agentSigner;
    this.logger = logger || ((s) => console.log(s));
    this.riskPct = riskPct;
    this.cfg = { maxExposure, exits }; // strategy config; the stress replay disables exits to prove the vault still protects funds

    this.history = [];        // price history (quote per base, float)
    this.equityCurve = [];    // {tick, equity, price}
    this.trades = [];         // executed trades
    this.rejections = [];     // rejected attempts (pre-flight or on-chain)
    this.haltEvents = [];
    this.tickCount = 0;
    this.positionBase = 0;    // float, tracked from vault reads
    this.avgEntry = null;
    this.lastSnapshot = null;
    this.ownerResetUsed = false;
  }

  log(s) { this.logger(s); }

  async readState() {
    const [eq, peak, dayStart, halted, haltReason, qBal, bBal, params, tradeCount] = await Promise.all([
      this.vault.equity(), this.vault.peakEquity(), this.vault.dayStartEquity(),
      this.vault.halted(), this.vault.haltReason().catch(() => ''),
      this.quote.balanceOf(await this.vault.getAddress()),
      this.base.balanceOf(await this.vault.getAddress()),
      this.vault.params(), this.vault.tradeCount(),
    ]);
    return {
      equity: fmt(eq), peakEquity: fmt(peak), dayStartEquity: fmt(dayStart),
      dailyPnl: fmt(eq) - fmt(dayStart),
      drawdownPct: fmt(peak) > 0 ? (fmt(peak) - fmt(eq)) / fmt(peak) * 100 : 0,
      halted, haltReason,
      quoteBalance: fmt(qBal), baseBalance: fmt(bBal),
      params: {
        maxTradeQuote: fmt(params.maxTradeQuote),
        dailyLossBps: Number(params.dailyLossBps),
        maxDrawdownBps: Number(params.maxDrawdownBps),
        cooldownSec: Number(params.cooldownSec),
        maxPriceAgeSec: Number(params.maxPriceAgeSec),
      },
      tradeCount: Number(tradeCount),
    };
  }

  /** Push the (simulated) market price on-chain via the feed keeper. */
  async pushPrice(price) {
    const tx = await this.feed.setPrice(ethers.parseUnits(price.toFixed(6), 18), { gasLimit: GAS.setPrice });
    await tx.wait();
  }

  /** One strategy step at the given market price. Returns a snapshot. */
  async tick(price, phase = '') {
    this.tickCount += 1;
    await this.pushPrice(price);
    // Keeper heartbeat: let the vault re-mark and auto-halt on breaches.
    await (await this.vault.pokeRisk({ gasLimit: GAS.pokeRisk })).wait();

    let st = await this.readState();
    this.history.push(price);
    this.positionBase = st.baseBalance;

    let action = 'HOLD';
    if (st.halted) {
      action = 'HALTED';
      if (!this.prevHalted) {
        this.haltEvents.push({ tick: this.tickCount, reason: st.haltReason, equity: st.equity });
      }
    } else {
      action = await this.decide(st, price);
    }
    this.prevHalted = st.halted;

    st = await this.readState();
    this.positionBase = st.baseBalance;
    const snap = { tick: this.tickCount, price, phase, equity: st.equity, action, halted: st.halted };
    this.equityCurve.push(snap);
    this.lastSnapshot = { ...snap, state: st };
    this.log(
      `[tick ${String(this.tickCount).padStart(3, '0')}] ${phase.padEnd(9)} price=${price.toFixed(2)} ` +
      `equity=${st.equity.toFixed(2)} base=${st.baseBalance.toFixed(4)} action=${action}${st.halted ? ` HALTED(${st.haltReason})` : ''}`
    );
    return snap;
  }

  async decide(st, price) {
    const fast = sma(this.history, 5);
    const slow = sma(this.history, 20);
    if (fast == null || slow == null) return 'WARMUP';
    const cap = st.params.maxTradeQuote;
    const size = Math.min(cap, st.equity * this.riskPct);
    const baseValue = st.baseBalance * price;

    // Position-level stop-loss first (unless exits are disabled — stress mode).
    if (this.cfg.exits && this.avgEntry && st.baseBalance * price >= 5 && price < this.avgEntry * 0.95) {
      return this.tryTrade(false, this.sellAmount(st, price, cap), price, 'STOP_LOSS');
    }
    // Momentum / mean-reversion entries.
    const momentumBuy = fast > slow * 1.001;
    // Dip-buying requires the bleed to slow first (last tick not down >0.2%),
    // otherwise we would keep catching a falling knife through a crash.
    const prev = this.history.length >= 2 ? this.history[this.history.length - 2] : price;
    const stabilizing = price >= prev * 0.998;
    const dipBuy = price < slow * 0.97 && stabilizing;
    if ((momentumBuy || dipBuy) && baseValue < st.equity * this.cfg.maxExposure) {
      return this.tryTrade(true, size, price, momentumBuy ? 'MOMENTUM' : 'MEAN_REVERSION');
    }
    // Momentum exit. (Dust guard: below 5 sUSD of base the position is
    // considered closed — avoids zero-amount / rounding rejections.)
    if (this.cfg.exits && fast < slow * 0.999 && st.baseBalance * price >= 5) {
      return this.tryTrade(false, this.sellAmount(st, price, cap), price, 'MOMENTUM_EXIT');
    }
    return 'HOLD';
  }

  /**
   * Sell size in quote terms. Near-full exits are shaved by 0.2%: the vault
   * re-derives the base amount from the on-chain feed price (rounded), and an
   * exact 100% sell can overshoot the real balance by a rounding hair and
   * revert with INSUFFICIENT_BASE (observed in replay v1).
   */
  sellAmount(st, price, cap) {
    const baseValue = st.baseBalance * price;
    let amt = Math.min(cap, baseValue);
    if (amt > baseValue * 0.95) amt = baseValue * 0.998;
    return amt;
  }

  /** Pre-flight with checkTrade, then execute. Rejections are logged, never hidden. */
  async tryTrade(isBuy, quoteAmount, price, signal) {
    if (quoteAmount <= 0) return 'HOLD';
    const amount = ethers.parseUnits(quoteAmount.toFixed(6), 18);
    if (amount === 0n) return 'HOLD'; // sub-wei dust after rounding
    const [ok, reason] = await this.vault.checkTrade(isBuy, amount);
    if (!ok) {
      this.rejections.push({ tick: this.tickCount, isBuy, quoteAmount, reason, signal });
      this.log(`  -> REJECTED by RiskVault pre-flight: ${reason} (signal=${signal}, amount=${quoteAmount.toFixed(2)})`);
      return `REJECTED:${reason}`;
    }
    try {
      const tx = await this.vault.executeTrade(isBuy, amount, { gasLimit: GAS.trade });
      const rc = await tx.wait();
      // Update average entry for the position stop-loss.
      if (isBuy) {
        const got = quoteAmount / price;
        const prev = this.positionBase;
        this.avgEntry = this.avgEntry && prev > 0 ? (this.avgEntry * prev + price * got) / (prev + got) : price;
      } else if (this.positionBase * price <= quoteAmount * 1.01) {
        this.avgEntry = null;
      }
      this.trades.push({ tick: this.tickCount, isBuy, quoteAmount, price, signal, txHash: rc.hash });
      this.log(`  -> ${isBuy ? 'BUY' : 'SELL'} ${quoteAmount.toFixed(2)} sUSD @ ${price.toFixed(2)} (signal=${signal}) tx=${rc.hash.slice(0, 12)}…`);
      return isBuy ? 'BUY' : 'SELL';
    } catch (e) {
      const msg = (e.shortMessage || e.message || 'tx failed').slice(0, 120);
      this.rejections.push({ tick: this.tickCount, isBuy, quoteAmount, reason: `ONCHAIN_REVERT:${msg}`, signal });
      this.log(`  -> ON-CHAIN REVERT: ${msg} (signal=${signal})`);
      return 'REVERTED';
    }
  }

  /**
   * Deliberate oversized order — used by the replay/demo to prove the vault
   * rejects trades above the single-trade cap even from the authorized agent.
   */
  async demonstrateOversizedRejection() {
    const st = await this.readState();
    const amount = st.params.maxTradeQuote * 5;
    const amt = ethers.parseUnits(amount.toFixed(6), 18);
    const [ok, reason] = await this.vault.checkTrade(true, amt);
    this.log(`[demo] oversized order attempt: ${amount.toFixed(2)} sUSD (cap=${st.params.maxTradeQuote}) -> checkTrade ok=${ok} reason=${reason}`);
    try {
      const tx = await this.vault.executeTrade(true, amt, { gasLimit: GAS.trade });
      await tx.wait();
      this.log('[demo] WARNING: oversized order was NOT rejected');
      return false;
    } catch (e) {
      this.rejections.push({ tick: this.tickCount, isBuy: true, quoteAmount: amount, reason: 'OVERSIZED_ONCHAIN_REVERT', signal: 'DEMO' });
      this.log(`[demo] oversized order reverted on-chain as designed: ${(e.shortMessage || e.message).slice(0, 100)}`);
      return true;
    }
  }

  /** Re-read on-chain state into the UI snapshot (after owner actions). */
  async refreshSnapshot() {
    const st = await this.readState();
    this.positionBase = st.baseBalance;
    if (this.lastSnapshot) this.lastSnapshot = { ...this.lastSnapshot, state: st, halted: st.halted };
    return st;
  }

  /** Execute a parsed natural-language command. Owner actions use the owner signer. */
  async handleCommand(raw) {
    const cmd = parseCommand(raw);
    const st = await this.readState();
    switch (cmd.action) {
      case 'status':
        return { ok: true, message: `equity=${st.equity.toFixed(2)} sUSD, dailyPnL=${st.dailyPnl.toFixed(2)}, base=${st.baseBalance.toFixed(4)}, halted=${st.halted}` };
      case 'trip':
        await (await this.vaultOwner.tripCircuitBreaker(cmd.reason, { gasLimit: GAS.admin })).wait();
        await this.refreshSnapshot();
        return { ok: true, message: 'Circuit breaker tripped. 熔断已触发，交易暂停。' };
      case 'reset':
        await (await this.vaultOwner.resetCircuitBreaker({ gasLimit: GAS.admin })).wait();
        await this.refreshSnapshot();
        return { ok: true, message: 'Circuit breaker reset by owner. 已恢复交易。' };
      case 'setParam': {
        const p = { ...st.params };
        if (cmd.key === 'maxTradeQuote') p.maxTradeQuote = cmd.value;
        else p[cmd.key] = cmd.value;
        const newParams = {
          maxTradeQuote: ethers.parseUnits(String(p.maxTradeQuote), 18),
          dailyLossBps: p.dailyLossBps, maxDrawdownBps: p.maxDrawdownBps,
          cooldownSec: p.cooldownSec, maxPriceAgeSec: p.maxPriceAgeSec,
        };
        await (await this.vaultOwner.updateParams(newParams, { gasLimit: GAS.admin })).wait();
        await this.refreshSnapshot();
        return { ok: true, message: `Param updated on-chain: ${cmd.key} = ${cmd.value} ${cmd.unit}. 参数已上链更新。` };
      }
      case 'trade': {
        const price = this.history.length ? this.history[this.history.length - 1] : 100;
        const r = await this.tryTrade(cmd.isBuy, cmd.quoteAmount, price, 'MANUAL');
        return { ok: r === 'BUY' || r === 'SELL', message: `Manual trade result: ${r}` };
      }
      case 'error':
        return { ok: false, message: cmd.message };
      default:
        return { ok: false, message: 'Command not understood. 无法识别该命令。Try: “把单笔上限改成 50”, “set daily loss to 2%”, “暂停”, “buy 200”.' };
    }
  }

  getState() {
    return {
      tick: this.tickCount,
      snapshot: this.lastSnapshot,
      equityCurve: this.equityCurve.slice(-300),
      trades: this.trades.slice(-50),
      rejections: this.rejections.slice(-20),
      haltEvents: this.haltEvents,
      riskPct: this.riskPct,
    };
  }
}

module.exports = { TradingAgent };
