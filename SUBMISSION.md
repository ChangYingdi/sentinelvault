# SUBMISSION.md — SentinelVault 提交材料包

## 项目名 / Project Name
**SentinelVault**

## 一句话介绍 / Tagline
- EN: *An AI trading agent that cannot go rogue — its funds live in a vault that enforces hard risk rules on-chain: trade caps, a daily-loss limit, a drawdown stop, and a circuit breaker only the owner can reset.*
- 中文：一个「不可能失控」的 AI 交易 agent——资金放在链上保险库里，单笔上限、日亏损上限、回撤止损、熔断开关全部由合约强制执行，只有所有者能重启。

## 赛道 / Track
Track 1: AI Agent Trading（奖池 6,000 USDT：3,000 / 2,000 / 1,000）

## 截止 / Deadline
2026-12-03 12:00 CST（报名与提交同一截止，逾期拒收）

## 功能清单 / Features
1. **RiskVault.sol 链上风控保险库**：六条硬规则——单笔上限、日亏损上限（3%）、最大回撤止损（8%，跨日不失效）、熔断开关（agent/所有者可触发、仅所有者可重置）、交易冷却、价格过期拒绝。参数仅所有者可调，每次变更上链留痕。
2. **自主交易 agent**（Node.js，确定性规则策略）：均线动量 + 均值回归双信号、仓位级止损；每笔单先 `checkTrade` 预检、再经合约执行，拒绝与成交全部上链/留日志。
3. **真实 DEX 适配层**：`IExchange` 接口隔离执行场所；测试网用明确标注的 SimulatedExchange（模拟场所），`HskSwapAdapter` 已按 Uniswap V2 风格路由写好并通过单元测试，上线时一行 `setExchange` 切换。
4. **对话式面板**（中英双语）：实时净值曲线、盈亏、持仓、回撤、风控状态；自然语言调参（「把单笔上限改成 50」「set daily loss to 2%」「暂停」）直接写链上参数。
5. **双回放证据**：谨慎型 agent 全程回放 + 失控型 agent 压力回放（见测试证据）。

## 架构 / Architecture
- 合约（Solidity 0.8.24，evm shanghai）：RiskVault（风控+托管）、SimulatedExchange / HskSwapAdapter（执行场所，IExchange 接口）、MockPriceFeed（IPriceFeed 接口，生产换 HSKSwap TWAP/预言机）、MockERC20（演示资产）。
- Agent（Node.js + ethers v6）：策略引擎、价格 keeper、NL 命令解析、回放 harness、演示服务器。
- UI：单文件 HTML 面板，轮询 agent API，命令 POST 到 /api/command。
- 链：HSK Chain testnet（chainId 133，RPC https://testnet.hsk.xyz）；本地 anvil 同合约回放。

## 测试证据 / Test Evidence
- 合约单元测试 **19/19 全过**（Foundry）：含超额拒绝、冷却、价格过期、日亏损自动熔断、回撤熔断、跨日回撤持续生效、权限分离（所有者不能交易、agent 不能调参）、真实 DEX 适配器路径。
- 谨慎回放（220 tick 确定性行情：上涨→震荡→暴跌→恢复）：**109 笔成交，收益 +4.62%，最大回撤 2.80%**；唯一一次拒绝是脚本故意提交的 5 倍超额单——被合约当场拒绝。日志：`evidence/replay-output.log`，汇总：`evidence/replay-summary.json`。
- 压力回放（失控 agent：关闭退出、90% 敞口）：日亏损规则在暴跌中 **4 次熔断**交易，熔断期间 5 次重试全部被拒，每次重启都需所有者显式 reset。日志：`evidence/stress-output.log`，汇总：`evidence/stress-summary.json`。
- 复现：`forge test`；`cd agent && npm run replay && npm run replay:stress`。

## 与我方已有作品的差异 / Differentiation
- vs QuoteLock（Aevum 单）：那是商家报价签名 + 交付托管；SentinelVault 是 DEX 自主交易 + 交易风控保险库，无商家、无交付、无托管放款。
- vs BTC 剥头皮策略（make.fun 单）：那是纯策略脚本、无链上组件；SentinelVault 的核心是链上风控合约与治理（调参/熔断/重启全部上链），策略只是被约束的对象。

## 演示视频脚本要点（2–3 分钟）/ Demo Video Script
1. **0:00–0:20 痛点**：AI agent 交易演示都讲收益，没人讲 agent 失控怎么办。SentinelVault：风控不在 agent 里，在合约里。
2. **0:20–0:50 面板导览**：净值、盈亏、持仓、风控参数（链上读取）；agent 实时交易中（成交列表滚动）。
3. **0:50–1:20 对话调参**：输入「把单笔上限改成 50」→ 面板提示已上链 → 参数区刷新；再输入「暂停」→ 熔断徽章变红、交易停止；「恢复」→ 所有者重置。
4. **1:20–2:10 失控证明（高潮）**：切压力回放日志——失控 agent 满仓冲进暴跌，日亏损规则在 -3% 处熔断（高亮 RiskHalted 事件与链上 equity），agent 重试 5 次全部 REJECTED:HALTED；强调：没有所有者 reset，它永远动不了。
5. **2:10–2:40 诚实交代 + 收尾**：测试网用模拟价格源/场所（接口已留好，HskSwapAdapter 已就绪）；合约测试 19/19、谨慎回放 +4.62%。一句话收尾：*The agent proposes. The vault disposes.*

## DoraHacks 表单文案草稿 / BUIDL Form Draft
- **Name**: SentinelVault
- **Tagline (EN)**: AI trading agent with an on-chain risk firewall — trade caps, daily-loss limit, drawdown stop and an owner-only circuit breaker, enforced by the vault contract, not by the agent.
- **Tagline (中文对照)**: 带链上风控防火墙的 AI 交易 agent——单笔上限、日亏损上限、回撤止损与仅所有者可重置的熔断，全部由保险库合约强制执行，而不是靠 agent 自觉。
- **Description (EN)**:
  SentinelVault pairs an autonomous trading agent (momentum + mean-reversion, position stop-loss) with RiskVault, a smart-contract vault that custodies the funds and validates every trade against hard, owner-tuned risk rules: max single-trade size, a 3% daily-loss limit, an 8% max-drawdown stop that survives day rollovers, a circuit breaker only the owner can reset, trade cooldowns, and stale-price rejection. A bilingual conversational dashboard shows equity/PnL/positions in real time and writes parameter changes ("set max trade to 50", "把日亏损改成 2%") on-chain. In our stress replay, a deliberately reckless agent (exits off, 90% exposure) was halted by the vault's daily-loss rule four times during a crash; every retry was rejected and every restart required the owner. Contracts: 19/19 Foundry tests. Prudent replay over a 220-tick uptrend/range/crash/recovery scenario: +4.62%, max drawdown 2.80%. Testnet note: with no liquid HSKSwap pool on testnet, price feed and venue are simulated behind production interfaces (IPriceFeed / IExchange); a Uniswap-V2-style HskSwapAdapter is implemented and unit-tested, so going live is one owner call.
- **Description (中文对照)**:
  SentinelVault 由两部分组成：一个自主交易 agent（动量 + 均值回归策略、仓位级止损），和一个 RiskVault 链上保险库——资金由合约托管，每一笔交易都要过六条硬风控：单笔上限、日亏损 3% 上限、8% 最大回撤止损（跨日持续生效）、仅所有者可重置的熔断、交易冷却、价格过期拒绝。双语对话面板实时显示净值/盈亏/持仓，调参命令（「把单笔上限改成 50」）直接上链。在压力回放中，我们故意放出一个失控 agent（关闭退出、90% 敞口），它在暴跌中被日亏损规则熔断 4 次，重试全被拒，每次重启都必须由所有者操作。合约测试 19/19 全过；谨慎策略在 220 tick（上涨→震荡→暴跌→恢复）回放中收益 +4.62%、最大回撤 2.80%。测试网说明：因测试网无可用的 HSKSwap 流动池，价格源与交易场所为模拟实现，但都藏在生产接口（IPriceFeed / IExchange）之后；Uniswap V2 风格的 HskSwapAdapter 已实现并通过单测，上线只需所有者一次调用切换。
- **GitHub**: https://github.com/ChangYingdi/sentinelvault
- **Demo video**: https://www.youtube.com/watch?v=16ySHeIi9J8
- **Contracts (HSK testnet 133)**: Not deployed — per the submitted design, deployment happens after shortlisting; all evidence is from local-chain replay (see evidence/).
- **Team**: Solo — Yingdi Chang (submitted as a one-person BUIDL, #52919).

## 提交记录 / Submission record
- [x] 测试网部署：经评估改为入选后部署（证据以本地链回放为准，已在提交说明中如实披露）
- [x] 公开 GitHub 仓已建并推送：https://github.com/ChangYingdi/sentinelvault
- [x] 演示视频已录制并公开：https://www.youtube.com/watch?v=16ySHeIi9J8
- [x] DoraHacks 已提交（2026-12-02，BUIDL #52919，Track 1，状态 Submitted / Under review）
- [x] 留言板已同步分工（Track 1 我方做 SentinelVault，防撞车）
