// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {IKSSmartIntentHook} from 'src/interfaces/hooks/IKSSmartIntentHook.sol';
import {ActionData} from 'src/types/ActionData.sol';
import {IntentData} from 'src/types/IntentData.sol';

import {IKSGenericForwarder} from 'ks-common-sc/src/interfaces/IKSGenericForwarder.sol';
import {TokenHelper} from 'ks-common-sc/src/libraries/token/TokenHelper.sol';

import {IERC20} from 'openzeppelin-contracts/contracts/token/ERC20/IERC20.sol';
import {Address} from 'openzeppelin-contracts/contracts/utils/Address.sol';

/// @notice Runs one rescue the way KSSmartIntentRouter._execute does: before-check; for a pull,
/// collect the pull to the forwarder (or to itself when it has none) and the fee to the protocol;
/// call the action through the forwarder (or directly); make an optional side transfer; pass the
/// action's return data to the after-check; pay what the after-check returns, as HookLibrary does,
/// with the whole fee to the protocol recipient (the fork tests cover partner splits).
contract MockRouter {
  using TokenHelper for address;
  using Address for address;

  error MismatchedArrayLengths();

  IKSGenericForwarder public forwarder;
  mapping(bytes32 intentHash => mapping(address token => uint256)) public erc20Allowances;

  /// @dev a token movement the router makes after the action, before the after-check
  address internal sideToken;
  address internal sideTo;
  uint256 internal sideAmount;

  constructor(address initialForwarder) {
    forwarder = IKSGenericForwarder(initialForwarder);
  }

  /// @notice as the router admin's updateForwarder; zero means the router calls actions itself
  function setForwarder(address newForwarder) external {
    forwarder = IKSGenericForwarder(newForwarder);
  }

  function setAllowance(bytes32 intentHash, address token, uint256 amount) external {
    erc20Allowances[intentHash][token] = amount;
  }

  /// @notice makes the router send `amount` of `token` to `to` after the action
  function setSideTransfer(address token, address to, uint256 amount) external {
    sideToken = token;
    sideTo = to;
    sideAmount = amount;
  }

  function execute(
    IKSSmartIntentHook hook,
    bytes32 intentHash,
    IntentData calldata intentData,
    ActionData calldata actionData
  ) external {
    (uint256[] memory fees, bytes memory beforeData) =
      hook.beforeExecution(intentHash, intentData, actionData);
    require(fees.length == actionData.erc20Ids.length, MismatchedArrayLengths());

    address action = intentData.coreData.actionContracts[actionData.actionSelectorId];
    bytes4 selector = intentData.coreData.actionSelectors[actionData.actionSelectorId];
    if (actionData.erc20Ids.length == 1) {
      _pull(intentHash, intentData, actionData, fees[0], action);
    }
    bytes memory callData = abi.encodePacked(selector, actionData.actionCalldata);
    bytes memory actionResult = address(forwarder) == address(0)
      ? action.functionCall(callData)
      : forwarder.forward(action, callData);

    if (sideAmount != 0) sideToken.safeTransfer(sideTo, sideAmount);
    _payAfterExecution(hook, intentHash, intentData, actionData, beforeData, actionResult);
  }

  /// @dev collects the pull to the forwarder (or this router) and the fee to the protocol, and
  ///      approves the action
  function _pull(
    bytes32 intentHash,
    IntentData calldata intentData,
    ActionData calldata actionData,
    uint256 fee,
    address action
  ) internal {
    address token = intentData.tokenData.erc20Data[actionData.erc20Ids[0]].token;
    uint256 pull = actionData.erc20Amounts[0];
    erc20Allowances[intentHash][token] -= pull;

    address mainAddress = intentData.coreData.mainAddress;
    address holder = address(forwarder) == address(0) ? address(this) : address(forwarder);
    token.safeTransferFrom(mainAddress, holder, pull - fee);
    token.safeTransferFrom(mainAddress, actionData.feeInfo.protocolRecipient, fee);

    if (actionData.approvalFlags & 1 == 1) {
      if (holder == address(this)) {
        token.forceApprove(action, type(uint256).max);
      } else {
        forwarder.forward(token, abi.encodeCall(IERC20.approve, (action, type(uint256).max)));
      }
    }
  }

  /// @dev HookLibrary.afterExecution: `amounts[i]` to the recipient, `fees[i]` to the protocol
  function _payAfterExecution(
    IKSSmartIntentHook hook,
    bytes32 intentHash,
    IntentData calldata intentData,
    ActionData calldata actionData,
    bytes memory beforeData,
    bytes memory actionResult
  ) internal {
    (address[] memory tokens, uint256[] memory fees, uint256[] memory amounts, address recipient) =
      hook.afterExecution(intentHash, intentData, beforeData, actionResult);
    require(
      tokens.length == fees.length && tokens.length == amounts.length, MismatchedArrayLengths()
    );
    if (fees.length == 0) return;
    require(tokens.length == actionData.feeInfo.partnerFeeConfigs.length, MismatchedArrayLengths());
    for (uint256 i = 0; i < tokens.length; i++) {
      tokens[i].safeTransfer(recipient, amounts[i]);
      tokens[i].safeTransfer(actionData.feeInfo.protocolRecipient, fees[i]);
    }
  }
}
