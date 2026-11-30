'use strict';
/**
 * Bilingual (EN / 中文) natural-language command parser for the SentinelVault
 * conversational panel. Produces structured actions; agent.js executes them
 * against the vault (parameter changes are owner-signed on-chain updates —
 * the risk rules themselves can never be edited by the agent, only tuned by
 * the owner through RiskVault.updateParams).
 */
function firstNumber(text) {
  const m = text.replace(/,/g, '').match(/(\d+(?:\.\d+)?)/);
  return m ? parseFloat(m[1]) : null;
}

function parseCommand(raw) {
  const text = String(raw || '').trim();
  if (!text) return { action: 'unknown' };
  const lower = text.toLowerCase();
  const num = firstNumber(text);

  if (/(暂停|停机|熔断|急停)/.test(text) || /\b(pause|halt|stop|circuit)/.test(lower)) {
    return { action: 'trip', reason: 'MANUAL_UI' };
  }
  if (/(恢复|重启|解除)/.test(text) || /\b(resume|reset|restart)/.test(lower)) {
    return { action: 'reset' };
  }
  if (/(单笔|每笔|max\s*trade|maxtrade|trade\s*size|仓位)/.test(text) || /(position)/.test(lower)) {
    if (num == null) return { action: 'error', message: 'missing number for max trade size' };
    return { action: 'setParam', key: 'maxTradeQuote', value: num, unit: 'sUSD' };
  }
  if (/(日亏损|日损失|daily\s*loss)/.test(text) || /daily/.test(lower)) {
    if (num == null) return { action: 'error', message: 'missing number for daily loss %' };
    return { action: 'setParam', key: 'dailyLossBps', value: Math.round(num * 100), unit: 'bps' };
  }
  if (/(回撤|drawdown)/i.test(text)) {
    if (num == null) return { action: 'error', message: 'missing number for drawdown %' };
    return { action: 'setParam', key: 'maxDrawdownBps', value: Math.round(num * 100), unit: 'bps' };
  }
  if (/(冷却|cooldown)/i.test(text)) {
    if (num == null) return { action: 'error', message: 'missing number for cooldown seconds' };
    return { action: 'setParam', key: 'cooldownSec', value: Math.round(num), unit: 'sec' };
  }
  if (/(买入|买|buy)/i.test(text)) {
    if (num == null) return { action: 'error', message: 'missing amount to buy' };
    return { action: 'trade', isBuy: true, quoteAmount: num };
  }
  if (/(卖出|卖|sell)/i.test(text)) {
    if (num == null) return { action: 'error', message: 'missing amount to sell' };
    return { action: 'trade', isBuy: false, quoteAmount: num };
  }
  if (/(状态|盈亏|持仓|余额|status|pnl|position|balance)/i.test(text)) {
    return { action: 'status' };
  }
  return { action: 'unknown' };
}

module.exports = { parseCommand };
