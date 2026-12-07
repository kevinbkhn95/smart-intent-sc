// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.0;

/**
 * @notice Parameters of Repay With Collateral (TDD Repay With Collateral, Contract design)
 * @param user the intent's mainAddress
 * @param collateral the underlying collateral; its aToken is the step's token
 * @param debtAsset the debt reserve repaid by this rescue
 * @param source 0 Morpho Blue, 1 Aave v3
 * @param flashAmount c: the collateral borrowed and sold
 * @param swapData the aggregator's call for c, with the action as sender and recipient
 * @param minSaleOut the fewest debtAsset units the sale may return
 * @param takeAmount p: the aTokens taken, fee included
 * @param fee the fee in the collateral, sent to the router
 */
struct RepayWithCollateralParams {
  address user;
  address collateral;
  address debtAsset;
  uint8 source;
  uint256 flashAmount;
  bytes swapData;
  uint256 minSaleOut;
  uint256 takeAmount;
  uint256 fee;
}

/// @title Liquidation Protection action: the functions a step can name as its strategy
interface IKSLiquidationProtectionAction {
  /// @notice Repays the user's debt from the funding token; any remainder goes back to the user
  /// @param asset the debt token pulled from the caller, the router's forwarder
  /// @param amount the net amount (pull minus fee) pulled from the caller
  /// @param rateMode must be 2 (variable rate)
  /// @param user the user whose debt is repaid and who receives any remainder
  function repay(address asset, uint256 amount, uint256 rateMode, address user) external;

  /// @notice Supplies the funding token as collateral for the user
  /// @param asset the collateral token pulled from the caller, the router's forwarder
  /// @param amount the net amount (pull minus fee) pulled from the caller
  /// @param user the user credited with the aTokens
  function supply(address asset, uint256 amount, address user) external;

  /// @notice Sells part of the user's collateral to repay debt, inside a flash loan
  /// @dev the hook's after-check reads the three values returned, which the router passes on
  /// @param p the rescue's parameters; the hook checks them before the call
  /// @return repaid the user's debt repaid, as the Pool's repay returned it, in `debtAsset` units
  /// @return refunded the `debtAsset` sent to the user's wallet because the debt was smaller
  /// @return aTokensTaken the user's aToken balance change across the action's own transfer, less
  ///         any aToken dust sent back after the withdraw
  function repayWithCollateral(RepayWithCollateralParams calldata p)
    external
    returns (uint256 repaid, uint256 refunded, uint256 aTokensTaken);
}
