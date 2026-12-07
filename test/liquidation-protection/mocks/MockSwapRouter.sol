// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.0;

import {IERC20} from 'openzeppelin-contracts/contracts/token/ERC20/IERC20.sol';
import {SafeERC20} from 'openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol';

/// @notice Aggregator stand-in for the fork tests: pays `rate` tokenOut per 1e18 tokenIn, at a set
/// price, and can call back into a target to test re-entrancy (TDD Repay With Collateral, Tests)
contract MockSwapRouter {
  using SafeERC20 for IERC20;

  uint256 public rate;
  address public reenterTarget;
  bytes public reenterData;

  function setRate(uint256 newRate) external {
    rate = newRate;
  }

  function setReenter(address target, bytes calldata data) external {
    reenterTarget = target;
    reenterData = data;
  }

  function swap(address tokenIn, address tokenOut, uint256 amountIn, address recipient)
    external
    returns (uint256 out)
  {
    IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);
    out = amountIn * rate / 1e18;
    IERC20(tokenOut).safeTransfer(recipient, out);

    if (reenterTarget != address(0)) {
      (bool ok, bytes memory ret) = reenterTarget.call(reenterData);
      if (!ok) {
        assembly ('memory-safe') {
          revert(add(ret, 32), mload(ret))
        }
      }
    }
  }
}
