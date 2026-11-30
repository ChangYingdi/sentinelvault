# DEPLOY.md — HSK Chain Testnet Deployment (chainId 133)

## Current status (2026-11-30)

**Not yet deployed to HSK testnet.** Everything else is built and tested
(contracts 19/19, agent, UI, dual replay evidence). Deployment is blocked on
exactly two operator prerequisites:

1. **No keystore exists on this machine** for the test-only signing address
   `0x000000573184807ab5bd59c77663c289833a8d09` (`~/.foundry/keystores` is empty).
2. **That address holds 0 HSK on testnet 133** (checked via
   `eth_getBalance` against https://testnet.hsk.xyz on 2026-11-30: `0x0`).

No mainnet funds are involved at any step below. Prize-claim mainnet
deployment (only if selected / winning, per the official rules) is a separate
step that requires the owner's explicit approval and real HSK for gas.

## Step 1 — Create the keystore (operator only, interactive)

The private key of the TEST-ONLY address must be entered locally by the
operator. Never paste it into chat, issues, or files.

```bash
export PATH="$HOME/.foundry/bin:$PATH"
cast wallet import hsk-test --interactive
# verify the imported address is 0x000000573184807ab5bd59c77663c289833a8d09
cast wallet address --account hsk-test
```

## Step 2 — Fund the test address with testnet HSK

Official route (HashKey Chain docs): get Sepolia ETH from a Sepolia faucet,
then bridge to HSKChain Testnet via the official bridge UI → testnet HSK.
(Unverified alternative noted during research: https://hsk.xyz/faucet —
confirm it is official before use.)

A few HSK is plenty: the full stack deploy is 5 small contracts.

## Step 3 — Deploy the full stack

```bash
cd ~/workspace/hsk-hackathon-2026/sentinelvault
export PATH="$HOME/.foundry/bin:$PATH"
# Optional: run the agent under a different key than the deployer/owner.
# export AGENT_ADDRESS=0x...
forge script script/Deploy.s.sol \
  --rpc-url https://testnet.hsk.xyz \
  --broadcast --account hsk-test
```

This deploys MockERC20 (sUSD/sAST), MockPriceFeed (100 sUSD), SimulatedExchange
(0.10% fee), RiskVault (cap 1,000 sUSD · daily loss 3% · drawdown 8% ·
cooldown 5s · price age 3600s), funds the venue inventory, and seeds the
vault with 100,000 sUSD.

## Step 4 — Record and verify

- Save the five contract addresses from the run output / `broadcast/`.
- Verify each on the testnet explorer: https://testnet-explorer.hskchain.net
- Sanity-check on-chain: `cast call <VAULT> "equity()(uint256)" --rpc-url https://testnet.hsk.xyz`
  should return 100000000000000000000000 (100,000 sUSD).

## Step 5 — Run the agent + dashboard against testnet

```bash
cd agent
RPC_URL=https://testnet.hsk.xyz \
VAULT_ADDR=0x… FEED_ADDR=0x… QUOTE_ADDR=0x… BASE_ADDR=0x… \
AGENT_KEY=0x… OWNER_KEY=0x… PUSH_PRICES=1 \
npm run serve   # http://localhost:8787
```

Notes:
- `PUSH_PRICES=1` makes the owner key act as the price keeper, pushing the
  deterministic simulated scenario to the testnet feed (the testnet demo has
  no real pool to read — see README "Honesty box"). Keys are supplied via env
  by the operator at runtime; they are never stored in this repo.
- The agent key needs a small amount of testnet HSK for gas; the owner key
  likewise (keeper pushes + parameter updates).

## Step 6 — After deployment

- Put the vault address + explorer links into SUBMISSION.md's DoraHacks draft.
- Record a fresh demo run against the testnet deployment for the video
  (script in SUBMISSION.md).
