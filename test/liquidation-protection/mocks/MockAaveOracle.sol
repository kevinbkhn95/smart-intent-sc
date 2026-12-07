// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {IAaveAddressesProvider} from 'src/interfaces/aave/IAaveAddressesProvider.sol';
import {IAavePriceOracle} from 'src/interfaces/aave/IAavePriceOracle.sol';

/// @notice Price oracle stand-in in Aave's base units (USD, 8 decimals); unset assets cost 1 USD
contract MockAaveOracle is IAavePriceOracle {
  uint256 public constant DEFAULT_PRICE = 1e8;

  mapping(address asset => uint256 price) internal prices;

  function setPrice(address asset, uint256 price) external {
    prices[asset] = price;
  }

  /// @inheritdoc IAavePriceOracle
  function getAssetPrice(address asset) external view returns (uint256) {
    uint256 price = prices[asset];
    return price == 0 ? DEFAULT_PRICE : price;
  }
}

/// @notice Addresses provider stand-in that names the mock oracle
contract MockAddressesProvider is IAaveAddressesProvider {
  address public immutable PRICE_ORACLE;

  constructor(address priceOracle) {
    PRICE_ORACLE = priceOracle;
  }

  /// @inheritdoc IAaveAddressesProvider
  function getPriceOracle() external view returns (address) {
    return PRICE_ORACLE;
  }
}
