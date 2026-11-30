'use strict';
/**
 * Deploys the full SentinelVault stack from Foundry artifacts.
 * Used by the local replay test and the demo server (anvil), and mirrored by
 * script/Deploy.s.sol for HSK Chain testnet deployment (see DEPLOY.md).
 */
const fs = require('fs');
const path = require('path');
const { ethers } = require('ethers');

const OUT = path.join(__dirname, '..', '..', 'out');

function artifact(name) {
  const p = path.join(OUT, `${name}.sol`, `${name}.json`);
  const j = JSON.parse(fs.readFileSync(p, 'utf8'));
  return { abi: j.abi, bytecode: j.bytecode.object };
}

async function deployStack(deployer, agentAddress, params) {
  const deploy = async (name, ...args) => {
    const a = artifact(name);
    const f = new ethers.ContractFactory(a.abi, a.bytecode, deployer);
    const c = await f.deploy(...args);
    await c.waitForDeployment();
    return c;
  };

  const quote = await deploy('MockERC20', 'Sentinel USD', 'sUSD');
  const base = await deploy('MockERC20', 'Sentinel Asset', 'sAST');
  const feed = await deploy('MockPriceFeed', ethers.parseUnits('100', 18));
  const exchange = await deploy('SimulatedExchange', await quote.getAddress(), await base.getAddress(), 10);

  const vault = await deploy(
    'RiskVault',
    await quote.getAddress(),
    await base.getAddress(),
    await feed.getAddress(),
    await exchange.getAddress(),
    agentAddress,
    params
  );

  // Venue inventory + vault seed capital (demo amounts).
  await (await quote.mint(await exchange.getAddress(), ethers.parseUnits('10000000', 18))).wait();
  await (await base.mint(await exchange.getAddress(), ethers.parseUnits('1000000', 18))).wait();
  await (await quote.mint(deployer.address, ethers.parseUnits('100000', 18))).wait();
  await (await quote.approve(await vault.getAddress(), ethers.parseUnits('100000', 18))).wait();
  await (await vault.depositQuote(ethers.parseUnits('100000', 18))).wait();

  return { quote, base, feed, exchange, vault };
}

const DEFAULT_PARAMS = {
  maxTradeQuote: ethers.parseUnits('1000', 18), // 1,000 sUSD per trade
  dailyLossBps: 300,                            // 3%
  maxDrawdownBps: 800,                          // 8%
  cooldownSec: 0,                               // demo/replay; testnet deploy uses 5 (Deploy.s.sol)
  maxPriceAgeSec: 3600,
};

module.exports = { deployStack, DEFAULT_PARAMS, artifact };
