// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.0;

/// @title Minimal Aave v3 price oracle interface
interface IAavePriceOracle {
  /// @notice The asset's price in the base currency (USD, 8 decimals), as the Pool values it
  function getAssetPrice(address asset) external view returns (uint256);
}
