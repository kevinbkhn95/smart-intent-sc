// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {MockAavePool} from './MockAavePool.sol';

import {IERC20} from 'openzeppelin-contracts/contracts/token/ERC20/IERC20.sol';

/// @notice Code a swap route can run between the before- and after-check (from the review of
/// 7 Dec 2026). Neither may count as proceeds of the sale.

/// @notice A limit-order book anyone can fill: the maker's token goes to the taker, the taker's
/// token goes to the maker's wallet
contract MockOrderBook {
  function fill(
    address maker,
    address makerToken,
    uint256 makerAmount,
    address takerToken,
    uint256 takerAmount
  ) external {
    IERC20(makerToken).transferFrom(maker, msg.sender, makerAmount);
    IERC20(takerToken).transferFrom(msg.sender, maker, takerAmount);
  }
}

/// @notice Stands in for Aave's liquidationCall, which the mock Pool does not have: repays the
/// user's debt and seizes the user's primary-reserve aTokens
contract MockLiquidator {
  MockAavePool internal immutable POOL;
  IERC20 internal immutable DEBT_TOKEN;

  constructor(MockAavePool pool, IERC20 debtToken) {
    POOL = pool;
    DEBT_TOKEN = debtToken;
  }

  function liquidate(address user, uint256 repayAmount, uint256 seizeAmount) external {
    DEBT_TOKEN.approve(address(POOL), repayAmount);
    POOL.repay(address(DEBT_TOKEN), repayAmount, 2, user);
    POOL.setCollateral(user, POOL.collateralOf(user) - seizeAmount);
  }
}
