'use strict';
/**
 * SentinelVault full replay test.
 *
 * Boots a local anvil chain, deploys the real contracts, and runs the trading
 * agent through the deterministic 220-tick price scenario (uptrend -> range
 * -> crash -> recovery). Scripted governance events included:
 *   - tick 30: a deliberate oversized order proves the vault's on-chain cap.
 *   - first halt: after 5 halted ticks the owner resets the circuit breaker
 *     once (and the agent halves its risk size), demonstrating that only the
 *     owner can restart a halted vault.
 * Evidence is written to ../evidence/replay-output.log and replay-summary.json.
 */
const { spawn } = require('child_process');
const fs = require('fs');
const path = require('path');
const { ethers } = require('ethers');
const { deployStack, DEFAULT_PARAMS } = require('./src/deployLocal');
const { TradingAgent } = require('./src/agent');
const { generateSeries } = require('./src/priceSim');

const PORT = 8546;
const RPC = `http://127.0.0.1:${PORT}`;
const EVIDENCE = path.join(__dirname, '..', 'evidence');

async function waitForRpc(provider, tries = 60) {
  for (let i = 0; i < tries; i++) {
    try { await provider.getBlockNumber(); return; } catch { await new Promise((r) => setTimeout(r, 500)); }
  }
  throw new Error('anvil did not start');
}

async function main() {
  fs.mkdirSync(EVIDENCE, { recursive: true });
  const logLines = [];
  const logger = (s) => { logLines.push(s); console.log(s); };

  const anvilBin = process.env.ANVIL_BIN || (fs.existsSync(path.join(process.env.HOME, '.foundry/bin/anvil')) ? path.join(process.env.HOME, '.foundry/bin/anvil') : 'anvil');
  const anvil = spawn(anvilBin, ['--port', String(PORT), '--silent'], { stdio: 'ignore' });
  try {
    const provider = new ethers.JsonRpcProvider(RPC);
    await waitForRpc(provider);
    // anvil default accounts: #0 = owner/keeper/deployer, #1 = agent.
    const owner = await provider.getSigner(0);
    const agentSigner = await provider.getSigner(1);

    const { quote, base, feed, vault } = await deployStack(owner, await agentSigner.getAddress(), DEFAULT_PARAMS);
    const vaultAddr = await vault.getAddress();
    logger(`[setup] RiskVault deployed at ${vaultAddr}`);
    logger(`[setup] agent=${await agentSigner.getAddress()} owner=${await owner.getAddress()}`);
    logger('[setup] params: maxTrade=1000 sUSD, dailyLoss=3%, maxDrawdown=8%, venueFee=0.10%');

    const agent = new TradingAgent({
      vault: vault.connect(agentSigner), feed, quote, base,
      agentSigner, keeperSigner: owner, ownerSigner: owner, logger, riskPct: 0.01,
    });

    const series = generateSeries(42, 100);
    logger(`[replay] running ${series.length} ticks (seed=42)`);
    let haltedTicks = 0;
    let ownerResetDone = false;

    for (let i = 0; i < series.length; i++) {
      const { price, phase } = series[i];
      const snap = await agent.tick(price, phase);

      if (i === 29) await agent.demonstrateOversizedRejection();

      if (snap.halted) {
        haltedTicks += 1;
        if (haltedTicks === 5 && !ownerResetDone) {
          ownerResetDone = true;
          logger('[governance] vault halted for 5 ticks -> owner resets circuit breaker; agent halves risk size (1.0% -> 0.5%)');
          await (await vault.connect(owner).resetCircuitBreaker({ gasLimit: 300_000 })).wait();
          agent.riskPct = 0.005;
        }
      } else {
        haltedTicks = 0;
      }
    }

    const st = await agent.readState();
    const equities = agent.equityCurve.map((s) => s.equity);
    let runningPeak = -Infinity;
    let maxDd = 0;
    for (const e of equities) {
      runningPeak = Math.max(runningPeak, e);
      if (runningPeak > 0) maxDd = Math.max(maxDd, ((runningPeak - e) / runningPeak) * 100);
    }
    const peak = Math.max(...equities);
    const summary = {
      scenario: 'seed=42, 220 ticks: UPTREND x60, RANGE x60, CRASH x35, RECOVERY x65',
      vault: vaultAddr,
      chain: 'anvil local (identical contracts deploy to HSK testnet 133 via script/Deploy.s.sol)',
      startEquity: equities[0],
      endEquity: st.equity,
      totalReturnPct: Number((((st.equity - 100000) / 100000) * 100).toFixed(3)),
      peakEquityObserved: Number(peak.toFixed(2)),
      maxDrawdownObservedPct: Number(maxDd.toFixed(3)),
      tradesExecuted: agent.trades.length,
      buys: agent.trades.filter((t) => t.isBuy).length,
      sells: agent.trades.filter((t) => !t.isBuy).length,
      rejections: agent.rejections.length,
      rejectionReasons: agent.rejections.map((r) => r.reason),
      haltEvents: agent.haltEvents,
      ownerResetUsed: ownerResetDone,
      finalHalted: st.halted,
      finalHaltReason: st.haltReason,
      finalBaseBalance: st.baseBalance,
      finalQuoteBalance: st.quoteBalance,
    };
    fs.writeFileSync(path.join(EVIDENCE, 'replay-summary.json'), JSON.stringify(summary, null, 2));
    fs.writeFileSync(path.join(EVIDENCE, 'replay-output.log'), logLines.join('\n') + '\n');
    logger('[summary] ' + JSON.stringify(summary, null, 2));
    console.log('\nREPLAY COMPLETE -> evidence/replay-summary.json');
  } finally {
    anvil.kill();
  }
}

main().catch((e) => { console.error('REPLAY FAILED:', e); process.exit(1); });
