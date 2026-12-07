// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.0;

import {Node} from '../../types/ConditionTree.sol';

/**
 * @notice Hook data signed by the user (TDD 2.4), decoded from `coreData.hookIntentData`
 * @param venue the Aave v3 Pool holding the position; must be the hook's Pool
 * @param marketId must be zero: Aave v3 has no market id (kept for venues that do, such as Morpho)
 * @param maxSlippageBps the most the sale may lose, in bps, at most 10,000; for Repay With Collateral only
 * @param takeBudgets the aTokens the action may take over the intent's life, for Repay With Collateral only
 * @param steps the rescue steps; the step id is the index
 */
struct LiquidationProtectionHookData {
  address venue;
  bytes32 marketId;
  uint256 maxSlippageBps;
  TokenBudget[] takeBudgets;
  ProtectionStep[] steps;
}

/**
 * @param token an aToken
 * @param amount the most the action may take over the intent's life
 */
struct TokenBudget {
  address token;
  uint256 amount;
}

/**
 * @notice One rescue step
 * @param conditions the condition tree of HEALTH_FACTOR_BASED and TIME_BASED leaves; node 0 is the root
 * @param actionSelectorId index into `coreData.actionSelectors`
 * @param token the funding token, or the aToken taken by Repay With Collateral
 * @param maxAmount cap per rescue; 0 = none
 * @param cumBudgetBps ceiling on spend after this step, in bps of the budget, at most 10,000; 0 = none
 * @param restoreHF the HF the rescue aims for, 1e18-scaled
 * @param minGap seconds between two fires
 * @param fireLimit how many times the step may fire; 0 = unlimited
 * @param maxFees the high 128 bits cap the fee rate on the pulled or taken token (1e6 = 100%); the low
 *        128 bits are unused, since no strategy charges a fee on another token
 */
struct ProtectionStep {
  Node[] conditions;
  uint8 actionSelectorId;
  address token;
  uint256 maxAmount;
  uint16 cumBudgetBps;
  uint256 restoreHF;
  uint32 minGap;
  uint8 fireLimit;
  uint256 maxFees;
}
