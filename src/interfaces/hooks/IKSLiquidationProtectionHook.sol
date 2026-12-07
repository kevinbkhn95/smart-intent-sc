// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.0;

/// @title Call guard exposed by the Liquidation Protection hook to its action
interface IKSLiquidationProtectionHook {
  /// @notice Consumes the call recorded by the current transaction's before-check
  /// @dev Reverts unless msg.sender and callHash equal the recorded action and call hash
  /// @param callHash keccak256 of the action call data (the bytes after the selector)
  function useCall(bytes32 callHash) external;
}
