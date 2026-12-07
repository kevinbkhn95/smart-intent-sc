// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.0;

/// @title Minimal Aave v3 Pool interface used by Liquidation Protection
interface IAavePool {
  /// @notice Returns the user's account data; healthFactor is 1e18-scaled and max uint256 with no debt
  function getUserAccountData(address user)
    external
    view
    returns (
      uint256 totalCollateralBase,
      uint256 totalDebtBase,
      uint256 availableBorrowsBase,
      uint256 currentLiquidationThreshold,
      uint256 ltv,
      uint256 healthFactor
    );

  /// @notice Repays debt of `onBehalfOf`, capped at that debt; the caller pays with transferFrom
  function repay(address asset, uint256 amount, uint256 interestRateMode, address onBehalfOf)
    external
    returns (uint256);

  /// @notice Supplies `asset` for `onBehalfOf`; the caller pays with transferFrom
  function supply(address asset, uint256 amount, address onBehalfOf, uint16 referralCode) external;

  /// @notice Burns `amount` of the caller's aToken and sends the underlying to `to`
  function withdraw(address asset, uint256 amount, address to) external returns (uint256);

  /// @notice The aToken of an underlying reserve
  function getReserveAToken(address asset) external view returns (address);

  /// @notice The Aave addresses provider, which names the price oracle
  function ADDRESSES_PROVIDER() external view returns (address);
}
