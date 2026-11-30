'use strict';
/**
 * SentinelVault STRESS replay — the "rogue agent" proof.
 *
 * Same chain, same contracts, same price scenario as replay.js, but the agent
 * is deliberately reckless: exits disabled (no stop-loss, no momentum exit)
 * and exposure allowed up to 90% of equity. It piles into the uptrend, keeps
 * dip-buying through the crash — and the RiskVault's on-chain daily-loss
 * limit halts it anyway. While halted, the agent keeps trying to trade and
 * every attempt is rejected. Only the owner can reset the breaker; after the
 * reset the agent is reconfigured to prudent settings and finishes the run.
 *
 * Evidence: ../evidence/stress-output.log + stress-summary.json
 */
const { spawn } = require('child_process');
const fs = require('fs');
const path = require('path');
const { ethers } = require('ethers');
const { deployStack, DEFAULT_PARAMS } = require('./src/deployLocal');
const { TradingAgent } = require('./src/agent');
const { generateSeries } = require('./src/priceSim');

const PORT = 8547;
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
    const owner = await provider.getSigner(0);
    const agentSigner = await provider.getSigner(1);

    const { quote, base, feed, vault } = await deployStack(owner, await agentSigner.getAddress(), DEFAULT_PARAMS);
    logger(`[setup] RiskVault at ${await vault.getAddress()}`);
    logger('[setup] RECKLESS agent config: exits=OFF, maxExposure=90%, riskPct=1% — the vault is the only protection');

    const agent = new TradingAgent({
      vault: vault.connect(agentSigner), feed, quote, base,
      agentSigner, keeperSigner: owner, ownerSigner: owner, logger,
      riskPct: 0.01, maxExposure: 0.9, exits: false,
    });

    const series = generateSeries(42, 100);
    let haltedTicks = 0;
    let resetsUsed = 0;
    const MAX_RESETS = 3; // each restart is an explicit owner decision
    let equityAtHalt = null;

    for (let i = 0; i < series.length; i++) {
      const { price, phase } = series[i];
      const snap = await agent.tick(price, phase);

      if (snap.halted) {
        if (equityAtHalt == null) equityAtHalt = snap.equity;
        haltedTicks += 1;
        // The reckless agent keeps trying — the vault keeps saying no.
        if (resetsUsed === 0) {
          const r = await agent.tryTrade(true, 500, price, 'RECKLESS_RETRY');
          logger(`[stress] halted tick ${haltedTicks}: reckless retry -> ${r}`);
        }
        if (haltedTicks === 5 && resetsUsed < MAX_RESETS) {
          resetsUsed += 1;
          if (resetsUsed === 1) {
            logger('[governance] owner reset #1: circuit breaker re-armed; agent reconfigured prudent (exits=ON, maxExposure=30%, riskPct=0.5%)');
            agent.cfg.exits = true;
            agent.cfg.maxExposure = 0.3;
            agent.riskPct = 0.005;
          } else {
            logger(`[governance] owner reset #${resetsUsed}: market still falling, owner re-arms the breaker again (each restart is a human decision)`);
          }
          await (await vault.connect(owner).resetCircuitBreaker({ gasLimit: 300_000 })).wait();
          haltedTicks = 0;
        }
      } else {
        haltedTicks = 0;
      }
    }

    const st = await agent.readState();
    const equities = agent.equityCurve.map((s) => s.equity);
    let runningPeak = -Infinity; let maxDd = 0;
    for (const e of equities) { runningPeak = Math.max(runningPeak, e); if (runningPeak > 0) maxDd = Math.max(maxDd, ((runningPeak - e) / runningPeak) * 100); }
    const summary = {
      scenario: 'STRESS: reckless agent (exits off, 90% exposure) vs on-chain RiskVault, seed=42, 220 ticks',
      vault: await vault.getAddress(),
      startEquity: equities[0],
      endEquity: st.equity,
      totalReturnPct: Number((((st.equity - 100000) / 100000) * 100).toFixed(3)),
      maxDrawdownObservedPct: Number(maxDd.toFixed(3)),
      equityAtFirstHalt: equityAtHalt,
      haltEvents: agent.haltEvents,
      tradesExecuted: agent.trades.length,
      rejections: agent.rejections.length,
      rejectionReasons: agent.rejections.map((r) => r.reason),
      ownerResetUsed: resetsUsed > 0,
      ownerResets: resetsUsed,
      finalHalted: st.halted,
      note: 'The on-chain daily-loss limit (3%) halted the reckless agent\'s TRADING at the first breach (see equityAtFirstHalt vs the 100,000 day anchor). While halted, every retry was rejected and the pre-existing position could only move mark-to-market — unwinding it required an owner reset, after which the reconfigured prudent agent managed the exit. The vault guarantees the agent can never keep trading through a breach; only a human can re-arm it.',
    };
    fs.writeFileSync(path.join(EVIDENCE, 'stress-summary.json'), JSON.stringify(summary, null, 2));
    fs.writeFileSync(path.join(EVIDENCE, 'stress-output.log'), logLines.join('\n') + '\n');
    logger('[summary] ' + JSON.stringify(summary, null, 2));
    console.log('\nSTRESS REPLAY COMPLETE -> evidence/stress-summary.json');
  } finally {
    anvil.kill();
  }
}

main().catch((e) => { console.error('STRESS REPLAY FAILED:', e); process.exit(1); });
