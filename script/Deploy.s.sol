// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MockERC20} from "../src/MockERC20.sol";
import {MockPriceFeed} from "../src/MockPriceFeed.sol";
import {SimulatedExchange} from "../src/SimulatedExchange.sol";
import {RiskVault} from "../src/RiskVault.sol";

interface VmScript {
    function startBroadcast() external;
    function stopBroadcast() external;
    function envOr(string calldata name, address defaultValue) external returns (address);
}

/// @notice Deploys the full SentinelVault demo stack:
///         mock assets + simulated feed + simulated exchange + RiskVault,
///         funds the venue inventory and seeds the vault.
/// @dev Works against anvil (local replay) and HSK Chain testnet (chainId 133)
///      alike:  forge script script/Deploy.s.sol --rpc-url <url> --broadcast \
///                --private-key <test-account-key>
///      The agent address can be overridden with env AGENT_ADDRESS.
contract Deploy {
    VmScript internal constant vm = VmScript(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);

    function run() external returns (RiskVault vault, MockERC20 quote, MockERC20 base, MockPriceFeed feed, SimulatedExchange exchange) {
        address agent = vm.envOr("AGENT_ADDRESS", msg.sender);

        vm.startBroadcast();

        quote = new MockERC20("Sentinel USD", "sUSD");
        base = new MockERC20("Sentinel Asset", "sAST");
        feed = new MockPriceFeed(100e18); // 1 sAST = 100 sUSD
        exchange = new SimulatedExchange(address(quote), address(base), 10); // 0.10% venue fee

        RiskVault.RiskParams memory p = RiskVault.RiskParams({
            maxTradeQuote: 1_000e18,   // 1,000 sUSD per trade
            dailyLossBps: 300,         // 3% daily loss limit
            maxDrawdownBps: 800,       // 8% max drawdown
            cooldownSec: 5,            // 5s between trades (demo-friendly)
            maxPriceAgeSec: 3600
        });
        vault = new RiskVault(address(quote), address(base), address(feed), address(exchange), agent, p);

        // Venue inventory so the simulated exchange can settle both directions.
        quote.mint(address(exchange), 10_000_000e18);
        base.mint(address(exchange), 1_000_000e18);

        // Seed the vault with 100,000 sUSD of trading capital.
        quote.mint(msg.sender, 100_000e18);
        quote.approve(address(vault), 100_000e18);
        vault.depositQuote(100_000e18);

        vm.stopBroadcast();
    }
}
