'use strict';
/**
 * Deterministic simulated price source (SIMULATED — clearly labeled).
 *
 * HSK Chain testnet has no liquid HSKSwap pool for our mock pair, so demos and
 * the replay test are driven by this seeded scenario generator. The agent's
 * DexAdapter seam (see agent.js: pushPrice + RiskVault's IExchange) is where a
 * real HSKSwap pool / oracle feed plugs in for production — the strategy and
 * the on-chain risk rules do not change.
 *
 * Scenario (seeded, reproducible): uptrend -> range -> crash -> recovery.
 * The crash phase exists specifically to exercise the vault's daily-loss and
 * drawdown halts.
 */
function mulberry32(seed) {
  let a = seed >>> 0;
  return function () {
    a |= 0; a = (a + 0x6d2b79f5) | 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function generateSeries(seed = 42, startPrice = 100) {
  const rand = mulberry32(seed);
  const phases = [
    { ticks: 60, drift: 0.0025, vol: 0.006, label: 'UPTREND' },
    { ticks: 60, drift: 0.0, vol: 0.009, label: 'RANGE', anchor: 112 },
    { ticks: 35, drift: -0.011, vol: 0.012, label: 'CRASH' },
    { ticks: 65, drift: 0.0035, vol: 0.008, label: 'RECOVERY' },
  ];
  const series = [];
  let price = startPrice;
  for (const ph of phases) {
    for (let i = 0; i < ph.ticks; i++) {
      let ret = ph.drift + (rand() * 2 - 1) * ph.vol;
      if (ph.anchor) ret += (ph.anchor - price) / price * 0.03; // gentle mean reversion in range phase
      price = Math.max(1, price * (1 + ret));
      series.push({ price, phase: ph.label });
    }
  }
  return series;
}

module.exports = { generateSeries, mulberry32 };
