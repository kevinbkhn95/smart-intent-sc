// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.0;

/// @title Minimal Aave v3 addresses provider interface
interface IAaveAddressesProvider {
  /// @notice The price oracle; asset prices are in the base currency (USD, 8 decimals)
  function getPriceOracle() external view returns (address);
}
