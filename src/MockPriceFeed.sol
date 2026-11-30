// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Price feed interface consumed by RiskVault.
/// @dev Price is quote-per-base scaled by 1e18 (e.g. 2_500e18 = 1 BASE costs 2,500 QUOTE).
interface IPriceFeed {
    function price() external view returns (uint256);
    function updatedAt() external view returns (uint256);
}

/// @notice Owner-settable price feed used for the testnet demo and local replay.
/// @dev SIMULATED PRICE SOURCE: HSK Chain testnet has no production oracle for our
///      mock pair, so a keeper (the agent's price simulator) pushes prices here.
///      In production this contract is replaced by an HSKSwap TWAP / oracle adapter
///      exposing the exact same IPriceFeed interface — RiskVault does not change.
contract MockPriceFeed is IPriceFeed {
    address public owner;
    uint256 public override price;
    uint256 public override updatedAt;

    event PriceSet(uint256 price, uint256 updatedAt);

    constructor(uint256 initialPrice) {
        owner = msg.sender;
        price = initialPrice;
        updatedAt = block.timestamp;
        emit PriceSet(initialPrice, block.timestamp);
    }

    function setPrice(uint256 newPrice) external {
        require(msg.sender == owner, "MockPriceFeed: not owner");
        require(newPrice > 0, "MockPriceFeed: zero price");
        price = newPrice;
        updatedAt = block.timestamp;
        emit PriceSet(newPrice, block.timestamp);
    }

    function transferOwnership(address newOwner) external {
        require(msg.sender == owner, "MockPriceFeed: not owner");
        owner = newOwner;
    }
}
