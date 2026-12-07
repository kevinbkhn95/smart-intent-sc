// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.0;

/**
 * @notice BoolAddress is the packed form the zap FlashLoanAdapter reads: 1 bit boolean | 160 bits address
 * @dev Mirrors KyberNetwork/ks-zap-aggregation-public-sc src/types/BoolAddress.sol
 */
function toBoolAddress(bool boolValue, address addressValue) pure returns (uint256 result) {
  assembly ('memory-safe') {
    result := or(shl(160, boolValue), addressValue)
  }
}
