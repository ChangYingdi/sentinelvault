# SentinelVault — The On-Chain Risk Firewall for AI Trading Agents

**HSK Chain Horizon Hackathon · Seoul — Track 1: AI Agent Trading**

An autonomous trading agent whose funds live in a smart-contract vault that
enforces hard risk rules **on-chain**. The agent proposes trades; the vault
disposes. If the agent goes rogue, gets hacked, or its strategy breaks, it
still cannot lose more than the rules allow — because the rules are not in
the agent. They are in the contract.

> 链上风控保险库：agent 负责交易，合约负责风控。单笔上限、日亏损上限、最大回撤止损、
> 熔断开关全部写在 RiskVault 合约里，agent 无权修改、无从绕过。

## Why

Every AI trading agent demo shows the upside. Nobody shows what happens when
the agent misbehaves at 3 a.m. SentinelVault is built around that moment:
risk management that does not depend on the agent's own code being correct.

## How it works

```
        ┌────────────────────┐   checkTrade / executeTrade   ┌──────────────────────┐
        │  Trading Agent     │ ─────────────────────────────▶│  RiskVault (HSK)     │
        │  SMA momentum +    │                               │  · max trade size    │
        │  mean reversion +  │ ◀───────────── state ──────── │  · daily loss limit  │
        │  position stop-loss│                               │  · max drawdown stop │
        └─────────┬──────────┘                               │  · circuit breaker   │
                  │ prices (keeper)                          │  · cooldown, stale-  │
                  ▼                                          │    price rejection   │
        ┌────────────────────┐                               └──────────┬───────────┘
        │  Price Feed        │                                          │ IExchange
        │  (simulated on     │                               ┌──────────▼───────────┐
        │   testnet — see    │                               │  Venue: Simulated-   │
        │   "Honesty" below) │                               │  Exchange (testnet) /│
        └────────────────────┘                               │  HSKSwap via adapter │
        ┌────────────────────┐                               └──────────────────────┘
        │  Conversational UI │ ── NL commands (EN/中文) ──▶ owner-signed
        │  equity, PnL, risk │    "把单笔上限改成 50"         updateParams (on-chain)
        └────────────────────┘
```

### The six on-chain rules (RiskVault.sol)

| # | Rule | Enforcement |
|---|------|-------------|
| 1 | Max single-trade size | `executeTrade` reverts above the cap — even for the authorized agent |
| 2 | Daily loss limit (default 3%) | Mark-to-market vs day-start equity; breach auto-halts the vault |
| 3 | Max drawdown stop (default 8%) | Vs peak equity; survives day rollovers (peak never resets except by owner action) |
| 4 | Circuit breaker | Owner or agent can trip; **only the owner can reset** |
| 5 | Trade cooldown | Minimum seconds between trades, enforced in-contract |
| 6 | Stale-price rejection | Trades revert if the feed is older than `maxPriceAgeSec` |

Parameters are owner-tunable on-chain (`updateParams`) — that is exactly what
the conversational UI writes to when you type "把单笔上限改成 50" or
"set daily loss to 2%".

### Evidence (all reproducible)

- **19/19 Foundry unit tests** — caps, cooldown, stale price, daily-loss and
  drawdown auto-halts, cross-day drawdown persistence, role separation
  (owner cannot trade, agent cannot tune), the real-DEX adapter path.
- **Prudent replay** (deterministic 220-tick scenario: uptrend → range →
  crash → recovery): 109 trades, **+4.62%**, max drawdown **2.80%**, zero
  unintended rejections. The only rejection is the scripted oversized order
  (5× the cap) — rejected on-chain, as designed.
- **Stress replay** (same scenario, deliberately reckless agent: exits off,
  90% exposure): the vault's daily-loss rule halted trading **4 times**; all
  reckless retries while halted were rejected; every restart required an
  explicit owner reset. See `evidence/`.

## Quickstart (local, 2 minutes)

```bash
forge test                                   # 19 contract tests
cd agent && npm install
npm run replay                               # prudent-agent replay  -> ../evidence/
npm run replay:stress                        # rogue-agent proof   -> ../evidence/
npm run serve                                # dashboard           -> http://localhost:8787
```

HSK Chain testnet (chainId 133) deployment: see **DEPLOY.md**.

## Honesty box — what is simulated and why

HSK Chain testnet has no liquid HSKSwap pool for a demo pair, so the demo
runs on clearly-labeled simulated components behind production interfaces:

- `MockPriceFeed` — a keeper pushes the deterministic scenario prices.
  Production: an HSKSwap TWAP/oracle adapter implementing the same
  `IPriceFeed` interface. RiskVault does not change.
- `SimulatedExchange` — settles at feed price with a 0.10% fee, holding its
  own inventory. Production: `HskSwapAdapter`, already written and unit-tested
  against a V2-style router; switching is one owner call,
  `vault.setExchange(adapter)`.

Nothing about the risk layer is simulated. The vault, the rules, the halts
and the rejections are real contract behavior on any EVM chain.

## Layout

```
src/          RiskVault, SimulatedExchange, HskSwapAdapter, MockPriceFeed, MockERC20
test/         Foundry unit tests (19)
script/       Deploy.s.sol — full stack deploy (anvil / HSK testnet)
agent/        Node.js agent: strategy, NL command parser, replay harnesses, demo server
ui/           Conversational dashboard (single file)
evidence/     Replay logs + summaries (generated)
```
