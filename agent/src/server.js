'use strict';
/**
 * SentinelVault demo server: runs the agent against a local anvil deployment
 * (default) or an HSK testnet deployment (RPC_URL + addresses + keys via env),
 * and serves the conversational dashboard.
 *
 * Local demo:  npm run serve            -> http://localhost:8787
 * Testnet:     RPC_URL=https://testnet.hsk.xyz VAULT_ADDR=0x… FEED_ADDR=0x… \
 *              QUOTE_ADDR=0x… BASE_ADDR=0x… AGENT_KEY=0x… OWNER_KEY=0x… npm run serve
 * (testnet mode reads prices from the feed instead of pushing simulated ones
 *  unless PUSH_PRICES=1 with the feed owner's key as OWNER_KEY.)
 */
const http = require('http');
const fs = require('fs');
const path = require('path');
const { spawn } = require('child_process');
const { ethers } = require('ethers');
const { deployStack, DEFAULT_PARAMS, artifact } = require('./deployLocal');
const { TradingAgent } = require('./agent');
const { generateSeries } = require('./priceSim');

const PORT = Number(process.env.PORT || 8787);
const TICK_MS = Number(process.env.TICK_MS || 2000);

async function waitForRpc(provider, tries = 60) {
  for (let i = 0; i < tries; i++) {
    try { await provider.getBlockNumber(); return; } catch { await new Promise((r) => setTimeout(r, 500)); }
  }
  throw new Error('rpc did not start');
}

async function main() {
  let provider, ownerSigner, agentSigner, contracts, pushPrices = true;

  if (process.env.RPC_URL) {
    provider = new ethers.JsonRpcProvider(process.env.RPC_URL);
    ownerSigner = new ethers.Wallet(process.env.OWNER_KEY, provider);
    agentSigner = new ethers.Wallet(process.env.AGENT_KEY, provider);
    const mk = (name, addr, signer) => new ethers.Contract(addr, artifact(name).abi, signer);
    contracts = {
      vault: mk('RiskVault', process.env.VAULT_ADDR, agentSigner),
      feed: mk('MockPriceFeed', process.env.FEED_ADDR, ownerSigner),
      quote: mk('MockERC20', process.env.QUOTE_ADDR, agentSigner),
      base: mk('MockERC20', process.env.BASE_ADDR, agentSigner),
    };
    pushPrices = process.env.PUSH_PRICES === '1';
    console.log(`[server] testnet mode: vault=${process.env.VAULT_ADDR}`);
  } else {
    const anvilBin = process.env.ANVIL_BIN || (fs.existsSync(path.join(process.env.HOME, '.foundry/bin/anvil')) ? path.join(process.env.HOME, '.foundry/bin/anvil') : 'anvil');
    const anvil = spawn(anvilBin, ['--port', '8546', '--silent'], { stdio: 'ignore' });
    process.on('exit', () => anvil.kill());
    provider = new ethers.JsonRpcProvider('http://127.0.0.1:8546');
    await waitForRpc(provider);
    ownerSigner = await provider.getSigner(0);
    agentSigner = await provider.getSigner(1);
    contracts = await deployStack(ownerSigner, await agentSigner.getAddress(), { ...DEFAULT_PARAMS, cooldownSec: 0 });
    console.log(`[server] local demo: vault=${await contracts.vault.getAddress()}`);
  }

  const agent = new TradingAgent({
    vault: contracts.vault.connect(agentSigner), feed: contracts.feed, quote: contracts.quote, base: contracts.base,
    agentSigner, keeperSigner: ownerSigner, ownerSigner, logger: (s) => console.log(s), riskPct: 0.01,
  });

  // Drive the market: simulated scenario on loop (local), or feed reads (testnet).
  const series = generateSeries(42, 100);
  let idx = 0;
  const drive = async () => {
    try {
      if (pushPrices) {
        const { price, phase } = series[idx % series.length];
        idx += 1;
        await agent.tick(price, phase);
      } else {
        const p = Number(ethers.formatUnits(await contracts.feed.price(), 18));
        await agent.tick(p, 'LIVE');
      }
    } catch (e) {
      console.error('[server] tick error:', e.shortMessage || e.message);
    } finally {
      setTimeout(drive, TICK_MS);
    }
  };
  drive();

  const uiPath = path.join(__dirname, '..', '..', 'ui', 'index.html');
  const server = http.createServer(async (req, res) => {
    try {
      if (req.url === '/' || req.url === '/index.html') {
        res.writeHead(200, { 'content-type': 'text/html; charset=utf-8' });
        res.end(fs.readFileSync(uiPath));
      } else if (req.url === '/api/state') {
        res.writeHead(200, { 'content-type': 'application/json' });
        res.end(JSON.stringify(agent.getState()));
      } else if (req.url === '/api/command' && req.method === 'POST') {
        let body = '';
        req.on('data', (c) => (body += c));
        req.on('end', async () => {
          try {
            const { text } = JSON.parse(body || '{}');
            const out = await agent.handleCommand(text || '');
            res.writeHead(200, { 'content-type': 'application/json' });
            res.end(JSON.stringify(out));
          } catch (e) {
            res.writeHead(500, { 'content-type': 'application/json' });
            res.end(JSON.stringify({ ok: false, message: String(e.shortMessage || e.message) }));
          }
        });
      } else {
        res.writeHead(404); res.end('not found');
      }
    } catch (e) {
      res.writeHead(500); res.end(String(e.message));
    }
  });
  server.listen(PORT, () => console.log(`[server] SentinelVault dashboard -> http://localhost:${PORT}`));
}

main().catch((e) => { console.error('SERVER FAILED:', e); process.exit(1); });
