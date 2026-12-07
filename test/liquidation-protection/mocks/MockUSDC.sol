// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {ERC20Mock} from 'openzeppelin-contracts/contracts/mocks/token/ERC20Mock.sol';

/// @notice Six-decimal test token, so base-unit values match Aave's USD-base arithmetic
contract MockUSDC is ERC20Mock {
  function decimals() public pure override returns (uint8) {
    return 6;
  }
}
