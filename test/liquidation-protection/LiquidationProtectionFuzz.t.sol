// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {
  KSLiquidationProtectionHook
} from 'src/hooks/liquidation-protection/KSLiquidationProtectionHook.sol';
import {
  LiquidationProtectionConditions
} from 'src/hooks/liquidation-protection/LiquidationProtectionConditions.sol';
import {Condition, ConditionType, Node, OperationType} from 'src/types/ConditionTree.sol';

import {Test} from 'forge-std/Test.sol';

/// @dev exposes the condition library to the fuzzer
contract ConditionsHarness {
  function isDue(Node[] memory nodes, uint256 healthFactor, uint256 timestamp)
    external
    pure
    returns (bool)
  {
    return LiquidationProtectionConditions.isDue(nodes, healthFactor, timestamp);
  }
}

/// @dev exposes the hook's fee rule to the fuzzer
contract FeeHarness is KSLiquidationProtectionHook {
  constructor() KSLiquidationProtectionHook(new address[](0), address(1), 0) {}

  function checkAndComputeFee(uint256 pull, uint256 feeRate, uint256 maxFees)
    external
    pure
    returns (uint256)
  {
    return _checkAndComputeFee(pull, feeRate, maxFees);
  }
}

/// @notice Fuzz tests of the pure rules: the condition leaves and the fee cap
contract LiquidationProtectionFuzzTest is Test {
  uint256 internal constant FEE_DENOMINATOR = 1e6;
  uint256 internal constant MAX_PULL = 1e30;

  ConditionsHarness internal conditions;
  FeeHarness internal fees;

  function setUp() public {
    conditions = new ConditionsHarness();
    fees = new FeeHarness();
  }

  function testFuzz_hfLeafHoldsOnlyInsideTheHalfOpenBand(uint256 minHF, uint256 maxHF, uint256 hf)
    public
    view
  {
    Node[] memory nodes = _leaf(keccak256('HEALTH_FACTOR_BASED'), abi.encode(minHF, maxHF));

    bool isDue = conditions.isDue(nodes, hf, 0);

    assertEq(isDue, minHF <= hf && hf < maxHF);
  }

  function testFuzz_timeLeafHoldsOnlyInsideTheClosedWindow(
    uint256 start,
    uint256 end,
    uint256 timestamp
  ) public view {
    Node[] memory nodes = _leaf(keccak256('TIME_BASED'), abi.encode(start, end));

    bool isDue = conditions.isDue(nodes, 0, timestamp);

    assertEq(isDue, start <= timestamp && timestamp <= end);
  }

  function testFuzz_andOfBothLeavesHoldsOnlyWhenBothDo(
    uint256 hf,
    uint256 timestamp,
    uint256 maxHF,
    uint256 end
  ) public view {
    Node[] memory nodes = new Node[](3);
    uint256[] memory children = new uint256[](2);
    children[0] = 1;
    children[1] = 2;
    nodes[0] = Node({
      operationType: OperationType.AND,
      condition: Condition({conditionType: ConditionType.wrap(0), data: ''}),
      childrenIndexes: children
    });
    nodes[1] = _leaf(keccak256('HEALTH_FACTOR_BASED'), abi.encode(uint256(0), maxHF))[0];
    nodes[2] = _leaf(keccak256('TIME_BASED'), abi.encode(uint256(0), end))[0];

    bool isDue = conditions.isDue(nodes, hf, timestamp);

    assertEq(isDue, hf < maxHF && timestamp <= end);
  }

  function testFuzz_feeNeverExceedsTheSignedCap(
    uint256 pull,
    uint256 feeRate,
    uint256 maxFeeRate,
    uint128 unusedLowHalf
  ) public {
    pull = bound(pull, 0, MAX_PULL);
    feeRate = bound(feeRate, 0, 2 * FEE_DENOMINATOR);
    maxFeeRate = bound(maxFeeRate, 0, 2 * FEE_DENOMINATOR);
    uint256 maxFees = (maxFeeRate << 128) | unusedLowHalf;

    if (feeRate > maxFeeRate || feeRate > FEE_DENOMINATOR) {
      vm.expectRevert(
        abi.encodeWithSelector(
          KSLiquidationProtectionHook.FeeRateTooHigh.selector, feeRate, maxFeeRate
        )
      );
      fees.checkAndComputeFee(pull, feeRate, maxFees);
      return;
    }

    uint256 fee = fees.checkAndComputeFee(pull, feeRate, maxFees);

    assertEq(fee, pull * feeRate / FEE_DENOMINATOR, 'fee at the operator rate');
    assertLe(fee, pull * maxFeeRate / FEE_DENOMINATOR, 'never above the signed cap');
    assertLe(fee, pull, 'never above the pull');
  }

  function _leaf(bytes32 conditionType, bytes memory data)
    internal
    pure
    returns (Node[] memory nodes)
  {
    nodes = new Node[](1);
    nodes[0] = Node({
      operationType: OperationType.AND,
      condition: Condition({conditionType: ConditionType.wrap(conditionType), data: data}),
      childrenIndexes: new uint256[](0)
    });
  }
}
