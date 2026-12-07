// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {ConditionType, Node, OperationType} from '../../types/ConditionTree.sol';

/// @title Evaluates a step's condition tree for the HEALTH_FACTOR_BASED and TIME_BASED leaves
library LiquidationProtectionConditions {
  /// @notice condition type of a leaf that holds while the HF is in [minHF, maxHF)
  /// @dev the HF leaf is ours; the time leaf uses the hash Smart Exit's BaseConditionalHook uses
  ConditionType internal constant HEALTH_FACTOR_BASED =
    ConditionType.wrap(keccak256('HEALTH_FACTOR_BASED'));
  /// @notice condition type of a leaf that holds while the time is in [start, end]
  ConditionType internal constant TIME_BASED = ConditionType.wrap(keccak256('TIME_BASED'));

  /// @notice deepest path the hook evaluates; it reverts on reaching a deeper node. A branch that
  ///         short-circuits is not walked, so a tree can hold deeper nodes that never revert
  uint256 internal constant MAX_TREE_DEPTH = 8;

  error EmptyConditionTree();
  error InvalidConditionNode(uint256 index);
  error ConditionTreeTooDeep();
  error UnknownConditionType(bytes32 conditionType);

  /// @notice True when the tree holds at the given HF and timestamp
  function isDue(Node[] memory nodes, uint256 healthFactor, uint256 timestamp)
    internal
    pure
    returns (bool)
  {
    if (nodes.length == 0) revert EmptyConditionTree();
    return _evaluate(nodes, 0, healthFactor, timestamp, 0);
  }

  function _evaluate(
    Node[] memory nodes,
    uint256 index,
    uint256 healthFactor,
    uint256 timestamp,
    uint256 depth
  ) private pure returns (bool) {
    if (index >= nodes.length) revert InvalidConditionNode(index);
    if (depth > MAX_TREE_DEPTH) revert ConditionTreeTooDeep();

    Node memory node = nodes[index];
    if (node.childrenIndexes.length == 0) {
      return _evaluateLeaf(node, healthFactor, timestamp);
    }

    bool isAnd = node.operationType == OperationType.AND;
    for (uint256 i = 0; i < node.childrenIndexes.length; i++) {
      bool childResult =
        _evaluate(nodes, node.childrenIndexes[i], healthFactor, timestamp, depth + 1);
      if (childResult != isAnd) return childResult;
    }
    return isAnd;
  }

  function _evaluateLeaf(Node memory node, uint256 healthFactor, uint256 timestamp)
    private
    pure
    returns (bool)
  {
    ConditionType conditionType = node.condition.conditionType;
    if (ConditionType.unwrap(conditionType) == ConditionType.unwrap(HEALTH_FACTOR_BASED)) {
      (uint256 minHF, uint256 maxHF) = abi.decode(node.condition.data, (uint256, uint256));
      return minHF <= healthFactor && healthFactor < maxHF;
    }
    if (ConditionType.unwrap(conditionType) == ConditionType.unwrap(TIME_BASED)) {
      (uint256 startTimestamp, uint256 endTimestamp) =
        abi.decode(node.condition.data, (uint256, uint256));
      return startTimestamp <= timestamp && timestamp <= endTimestamp;
    }
    revert UnknownConditionType(ConditionType.unwrap(conditionType));
  }
}
