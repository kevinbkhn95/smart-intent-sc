// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.0;

/// @title KyberSwap zap FlashLoanAdapter (deployed on Base, shared and unchanged)
/// @dev Source: KyberNetwork/ks-zap-aggregation-public-sc, src/modules/flashloan/FlashLoanAdapter.sol
interface IFlashLoanAdapter {
  /// @dev flashLoanContext = source << 8 | receiverType; receiverType 0 is NORMAL
  function flashLoan(uint256 flashLoanContext, bytes calldata flashLoanParams, bytes calldata data)
    external
    payable;
}

/// @dev the FlashLoanSource values this strategy uses
uint256 constant FLASH_SOURCE_AAVE_V3 = 0;
uint256 constant FLASH_SOURCE_MORPHO_BLUE = 4;
