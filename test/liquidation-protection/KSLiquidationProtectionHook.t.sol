// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.0;

import {LiquidationProtectionBase} from './LiquidationProtectionBase.t.sol';

import {BaseHook} from 'src/hooks/base/BaseHook.sol';
import {BaseStatefulHook} from 'src/hooks/base/BaseStatefulHook.sol';
import {
  KSLiquidationProtectionHook
} from 'src/hooks/liquidation-protection/KSLiquidationProtectionHook.sol';
import {
  LiquidationProtectionConditions
} from 'src/hooks/liquidation-protection/LiquidationProtectionConditions.sol';
import {
  LiquidationProtectionHookData,
  ProtectionStep
} from 'src/hooks/liquidation-protection/LiquidationProtectionTypes.sol';
import {
  IKSLiquidationProtectionAction
} from 'src/interfaces/actions/IKSLiquidationProtectionAction.sol';
import {ActionData} from 'src/types/ActionData.sol';
import {Condition, ConditionType, Node, OperationType} from 'src/types/ConditionTree.sol';
import {IntentData} from 'src/types/IntentData.sol';

/// @notice Unit tests of the hook's checks, one failing alone per test (TDD 2.5)
contract KSLiquidationProtectionHookTest is LiquidationProtectionBase {
  function setUp() public override {
    super.setUp();
    _setLeveragedPosition();
  }

  // --- happy paths -------------------------------------------------------------------------

  function test_repayRescueRestoresHealthFactorAndRecordsFire() public {
    // Arrange
    ProtectionStep[] memory steps = _oneStep(_repayStep());
    IntentData memory intentData = _intent(steps);
    ActionData memory actionData = _repayAction(205e6, 0, 0);

    // Act
    _runRescue(intentData, actionData);

    // Assert
    assertEq(pool.debtOf(user), 795e6, 'debt repaid by the net amount');
    (uint256 fireCount, uint256 lastFiredAt) = hook.getStepRecord(INTENT_HASH, 0);
    assertEq(fireCount, 1, 'fire count');
    assertEq(lastFiredAt, START_TIME, 'last fire time');
  }

  function test_repayRescueEmitsRescued() public {
    ProtectionStep[] memory steps = _oneStep(_repayStep());
    ActionData memory actionData = _repayAction(205e6, 0, 0);

    vm.expectEmit(true, true, false, true, address(hook));
    emit KSLiquidationProtectionHook.Rescued(
      INTENT_HASH, 0, 205e6, 1.2e18, 1_509_433_962_264_150_943
    );
    _runRescue(_intent(steps), actionData);
  }

  function test_supplyRescueTopsUpCollateral() public {
    // Arrange: supply lifts the collateral, so HF 1.2 rises past the band's max only with enough
    ProtectionStep[] memory steps = new ProtectionStep[](1);
    steps[0] = _supplyStep();
    steps[0].actionSelectorId = SUPPLY_SELECTOR_ID;
    IntentData memory intentData = _intent(steps);
    ActionData memory actionData = _supplyAction(100e6, 0, 0);

    // Act
    _runRescue(intentData, actionData);

    // Assert
    assertEq(pool.collateralOf(user), 1600e6, 'collateral topped up');
    assertEq(pool.debtOf(user), 1000e6, 'debt untouched');
  }

  function test_feeIsPaidToProtocolAndNetAmountReachesForwarder() public {
    // Arrange
    ProtectionStep[] memory steps = _oneStep(_repayStep());
    IntentData memory intentData = _intent(steps);
    ActionData memory actionData = _repayAction(205e6, FEE_RATE, 0);
    uint256 pull = actionData.erc20Amounts[0];
    uint256 fee = pull * FEE_RATE / 1e6;

    // Act
    _runRescue(intentData, actionData);

    // Assert
    assertEq(usdc.balanceOf(protocolRecipient), fee, 'fee to protocol');
    assertEq(pool.debtOf(user), 1000e6 - (pull - fee), 'repaid the net of the fee');
    assertEq(usdc.balanceOf(address(forwarder)), 0, 'forwarder holds nothing afterwards');
    assertEq(
      router.erc20Allowances(INTENT_HASH, address(usdc)),
      BUDGET - pull,
      'budget counts the whole pull'
    );
  }

  // --- row: step exists ---------------------------------------------------------------------

  function test_revertsWhenStepIdDoesNotExist() public {
    IntentData memory intentData = _intent(_oneStep(_repayStep()));
    ActionData memory actionData = _repayAction(205e6, 0, 1);

    vm.expectRevert(abi.encodeWithSelector(KSLiquidationProtectionHook.InvalidStepId.selector, 1));
    _runRescue(intentData, actionData);
  }

  // --- row: venue is a known pool -----------------------------------------------------------

  function test_revertsWhenVenueIsNotTheHookPool() public {
    IntentData memory intentData = _intent(_oneStep(_repayStep()));
    LiquidationProtectionHookData memory hookData =
      abi.decode(intentData.coreData.hookIntentData, (LiquidationProtectionHookData));
    hookData.venue = makeAddr('rogueVenue');
    intentData.coreData.hookIntentData = abi.encode(hookData);

    vm.expectRevert(
      abi.encodeWithSelector(KSLiquidationProtectionHook.UnknownPool.selector, hookData.venue)
    );
    _runRescue(intentData, _repayAction(205e6, 0, 0));
  }

  // --- row: HF band -------------------------------------------------------------------------

  function test_revertsWhenHealthFactorBelowBandMin() public {
    IntentData memory intentData =
      _intent(_oneStep(_step(REPAY_SELECTOR_ID, 1.25e18, HF_BAND_MAX, 0, START_TIME + 1 days)));

    vm.expectRevert(abi.encodeWithSelector(KSLiquidationProtectionHook.StepNotDue.selector, 0));
    _runRescue(intentData, _repayAction(205e6, 0, 0));
  }

  function test_revertsWhenHealthFactorAtBandMax() public {
    // HF is 1.2; a band ending at exactly 1.2 must not hold (half-open band)
    IntentData memory intentData =
      _intent(_oneStep(_step(REPAY_SELECTOR_ID, 0, 1.2e18, 0, START_TIME + 1 days)));

    vm.expectRevert(abi.encodeWithSelector(KSLiquidationProtectionHook.StepNotDue.selector, 0));
    _runRescue(intentData, _repayAction(205e6, 0, 0));
  }

  function test_ladderOrTreeRunsTheStepWhoseBandHolds() public {
    // Arrange: OR(band [1.3, 2), band [0, 1.25)) with HF 1.2 holds through the second leaf
    ProtectionStep memory step = _repayStep();
    step.conditions = _orBands();
    IntentData memory intentData = _intent(_oneStep(step));

    // Act
    _runRescue(intentData, _repayAction(205e6, 0, 0));

    // Assert
    assertEq(pool.debtOf(user), 795e6);
  }

  function test_revertsWhenConditionTreeIsEmpty() public {
    ProtectionStep memory step = _repayStep();
    step.conditions = new Node[](0);

    vm.expectRevert(LiquidationProtectionConditions.EmptyConditionTree.selector);
    _runRescue(_intent(_oneStep(step)), _repayAction(205e6, 0, 0));
  }

  function test_revertsWhenConditionLeafIsUnknownType() public {
    ProtectionStep memory step = _repayStep();
    step.conditions = new Node[](1);
    step.conditions[0] = Node({
      operationType: OperationType.AND,
      condition: Condition({conditionType: ConditionType.wrap(keccak256('PRICE_BASED')), data: ''}),
      childrenIndexes: new uint256[](0)
    });

    vm.expectRevert(
      abi.encodeWithSelector(
        LiquidationProtectionConditions.UnknownConditionType.selector,
        ConditionType.unwrap(ConditionType.wrap(keccak256('PRICE_BASED')))
      )
    );
    _runRescue(_intent(_oneStep(step)), _repayAction(205e6, 0, 0));
  }

  function test_revertsWhenConditionChildIndexIsOutOfRange() public {
    ProtectionStep memory step = _repayStep();
    step.conditions = _band(0, HF_BAND_MAX, 0, START_TIME + 1 days);
    step.conditions[0].childrenIndexes[0] = 9;

    vm.expectRevert(
      abi.encodeWithSelector(LiquidationProtectionConditions.InvalidConditionNode.selector, 9)
    );
    _runRescue(_intent(_oneStep(step)), _repayAction(205e6, 0, 0));
  }

  function test_revertsWhenConditionTreeIsTooDeep() public {
    // A chain of single-child AND nodes deeper than the limit
    uint256 depth = 10;
    Node[] memory nodes = new Node[](depth + 1);
    for (uint256 i = 0; i < depth; i++) {
      uint256[] memory children = new uint256[](1);
      children[0] = i + 1;
      nodes[i] = Node({
        operationType: OperationType.AND,
        condition: Condition({conditionType: ConditionType.wrap(0), data: ''}),
        childrenIndexes: children
      });
    }
    nodes[depth] = Node({
      operationType: OperationType.AND,
      condition: _hfCondition(0, HF_BAND_MAX),
      childrenIndexes: new uint256[](0)
    });
    ProtectionStep memory step = _repayStep();
    step.conditions = nodes;

    vm.expectRevert(LiquidationProtectionConditions.ConditionTreeTooDeep.selector);
    _runRescue(_intent(_oneStep(step)), _repayAction(205e6, 0, 0));
  }

  // --- row: time window ---------------------------------------------------------------------

  function test_revertsBeforeTimeWindowStarts() public {
    IntentData memory intentData = _intent(
      _oneStep(_step(REPAY_SELECTOR_ID, 0, HF_BAND_MAX, START_TIME + 1 hours, START_TIME + 1 days))
    );

    vm.expectRevert(abi.encodeWithSelector(KSLiquidationProtectionHook.StepNotDue.selector, 0));
    _runRescue(intentData, _repayAction(205e6, 0, 0));
  }

  function test_revertsAfterTimeWindowEnds() public {
    IntentData memory intentData =
      _intent(_oneStep(_step(REPAY_SELECTOR_ID, 0, HF_BAND_MAX, 0, START_TIME - 1)));

    vm.expectRevert(abi.encodeWithSelector(KSLiquidationProtectionHook.StepNotDue.selector, 0));
    _runRescue(intentData, _repayAction(205e6, 0, 0));
  }

  // --- row: strategy ------------------------------------------------------------------------

  function test_revertsWhenActionSelectorIdDiffersFromStep() public {
    IntentData memory intentData = _intent(_oneStep(_repayStep()));

    vm.expectRevert(
      abi.encodeWithSelector(KSLiquidationProtectionHook.ActionSelectorMismatch.selector, 1, 0)
    );
    _runRescue(intentData, _supplyAction(205e6, 0, 0));
  }

  // --- row: funding token -------------------------------------------------------------------

  function test_revertsWhenPulledTokenIsNotStepToken() public {
    IntentData memory intentData =
      _intentWithSelectors(_oneStep(_repayStep()), _repayAndSupplySelectors(), address(otherToken));

    vm.expectRevert(
      abi.encodeWithSelector(
        KSLiquidationProtectionHook.TokenMismatch.selector, address(otherToken), address(usdc)
      )
    );
    _runRescue(intentData, _repayAction(205e6, 0, 0));
  }

  function test_revertsWhenFundingTokenIndexIsOutOfRange() public {
    ActionData memory actionData = _repayAction(205e6, 0, 0);
    actionData.erc20Ids[0] = 3;

    vm.expectRevert(BaseHook.InvalidTokenData.selector);
    _runRescue(_intent(_oneStep(_repayStep())), actionData);
  }

  function test_revertsWhenTwoTokensArePulled() public {
    ActionData memory actionData = _repayAction(205e6, 0, 0);
    uint256[] memory ids = new uint256[](2);
    uint256[] memory amounts = new uint256[](2);
    actionData.erc20Ids = ids;
    actionData.erc20Amounts = amounts;

    vm.expectRevert(BaseHook.InvalidTokenData.selector);
    _runRescue(_intent(_oneStep(_repayStep())), actionData);
  }

  function test_revertsWhenAnErc721IsPulled() public {
    ActionData memory actionData = _repayAction(205e6, 0, 0);
    actionData.erc721Ids = new uint256[](1);

    vm.expectRevert(BaseHook.InvalidTokenData.selector);
    _runRescue(_intent(_oneStep(_repayStep())), actionData);
  }

  function test_revertsWhenNoErc20IsNamed() public {
    ActionData memory actionData = _repayAction(205e6, 0, 0);
    actionData.erc20Ids = new uint256[](0);

    vm.expectRevert(BaseHook.InvalidTokenData.selector);
    _runRescue(_intent(_oneStep(_repayStep())), actionData);
  }

  // --- row: cap per rescue ------------------------------------------------------------------

  function test_revertsWhenPullExceedsCap() public {
    ProtectionStep memory step = _repayStep();
    step.maxAmount = 100e6;

    vm.expectRevert(
      abi.encodeWithSelector(KSLiquidationProtectionHook.CapExceeded.selector, 205e6, 100e6)
    );
    _runRescue(_intent(_oneStep(step)), _repayAction(205e6, 0, 0));
  }

  function test_capAllowsPullAtExactLimit() public {
    ProtectionStep memory step = _repayStep();
    step.maxAmount = 205e6;

    _runRescue(_intent(_oneStep(step)), _repayAction(205e6, 0, 0));
    assertEq(pool.debtOf(user), 795e6);
  }

  // --- row: share of budget -----------------------------------------------------------------

  function test_revertsWhenSpentPlusPullExceedsShare() public {
    // Arrange: 600 spent of a 1000 budget; a 50% share allows 500 in total, the pull makes 805
    router.setAllowance(INTENT_HASH, address(usdc), 400e6);
    ProtectionStep memory step = _repayStep();
    step.cumBudgetBps = 5000;

    vm.expectRevert(
      abi.encodeWithSelector(KSLiquidationProtectionHook.BudgetShareExceeded.selector, 805e6, 500e6)
    );
    _runRescue(_intent(_oneStep(step)), _repayAction(205e6, 0, 0));
  }

  function test_shareAllowsPullWithinRemainingShare() public {
    // Arrange: 200 spent (fees included, since the router debits the whole pull); 405 is within 500
    router.setAllowance(INTENT_HASH, address(usdc), 800e6);
    ProtectionStep memory step = _repayStep();
    step.cumBudgetBps = 5000;

    _runRescue(_intent(_oneStep(step)), _repayAction(205e6, 0, 0));
    assertEq(pool.debtOf(user), 795e6);
  }

  // --- row: fee -----------------------------------------------------------------------------

  function test_revertsWhenFeeRateAboveCap() public {
    ProtectionStep memory step = _repayStep();
    step.maxFees = uint256(FEE_RATE - 1) << 128;

    vm.expectRevert(
      abi.encodeWithSelector(
        KSLiquidationProtectionHook.FeeRateTooHigh.selector, FEE_RATE, FEE_RATE - 1
      )
    );
    _runRescue(_intent(_oneStep(step)), _repayAction(205e6, FEE_RATE, 0));
  }

  // --- row: minimum gap ---------------------------------------------------------------------

  function test_revertsWhenMinGapNotElapsed() public {
    IntentData memory intentData = _intent(_oneStep(_repayStep()));
    _runRescue(intentData, _repayAction(205e6, 0, 0));
    _pushHealthBackIntoBand();

    vm.warp(START_TIME + MIN_GAP - 1);
    vm.expectRevert(
      abi.encodeWithSelector(
        KSLiquidationProtectionHook.MinGapNotElapsed.selector, START_TIME, MIN_GAP
      )
    );
    _runRescue(intentData, _repayAction(100e6, 0, 0));
  }

  function test_minGapAllowsFireAtExactGap() public {
    IntentData memory intentData = _intent(_oneStep(_repayStep()));
    _runRescue(intentData, _repayAction(205e6, 0, 0));
    _pushHealthBackIntoBand();

    vm.warp(START_TIME + MIN_GAP);
    _runRescue(intentData, _repayAction(100e6, 0, 0));
    (uint256 fireCount,) = hook.getStepRecord(INTENT_HASH, 0);
    assertEq(fireCount, 2);
  }

  // --- row: call data -----------------------------------------------------------------------

  function test_revertsWhenCallDataAssetDiffers() public {
    ActionData memory actionData = _action(
      REPAY_SELECTOR_ID, abi.encode(address(otherToken), 205e6, uint256(2), user), 205e6, 0, 0
    );

    vm.expectRevert(KSLiquidationProtectionHook.CallDataMismatch.selector);
    _runRescue(_intent(_oneStep(_repayStep())), actionData);
  }

  function test_revertsWhenCallDataAmountIsNotPullMinusFee() public {
    ActionData memory actionData = _repayAction(205e6, FEE_RATE, 0);
    actionData.actionCalldata = abi.encode(address(usdc), 205e6 + 1, uint256(2), user);

    vm.expectRevert(KSLiquidationProtectionHook.CallDataMismatch.selector);
    _runRescue(_intent(_oneStep(_repayStep())), actionData);
  }

  function test_revertsWhenCallDataBeneficiaryIsNotMainAddress() public {
    ActionData memory actionData = _action(
      REPAY_SELECTOR_ID, abi.encode(address(usdc), 205e6, uint256(2), operator), 205e6, 0, 0
    );

    vm.expectRevert(KSLiquidationProtectionHook.CallDataMismatch.selector);
    _runRescue(_intent(_oneStep(_repayStep())), actionData);
  }

  function test_revertsWhenSupplyBeneficiaryIsNotMainAddress() public {
    ProtectionStep memory step = _supplyStep();
    step.actionSelectorId = SUPPLY_SELECTOR_ID;
    ActionData memory actionData =
      _action(SUPPLY_SELECTOR_ID, abi.encode(address(usdc), 100e6, operator), 100e6, 0, 0);

    vm.expectRevert(KSLiquidationProtectionHook.CallDataMismatch.selector);
    _runRescue(_intent(_oneStep(step)), actionData);
  }

  function test_revertsWhenSupplyAssetDiffers() public {
    ProtectionStep memory step = _supplyStep();
    step.actionSelectorId = SUPPLY_SELECTOR_ID;
    ActionData memory actionData =
      _action(SUPPLY_SELECTOR_ID, abi.encode(address(otherToken), 100e6, user), 100e6, 0, 0);

    vm.expectRevert(KSLiquidationProtectionHook.CallDataMismatch.selector);
    _runRescue(_intent(_oneStep(step)), actionData);
  }

  function test_revertsWhenSupplyAmountIsNotPullMinusFee() public {
    ProtectionStep memory step = _supplyStep();
    step.actionSelectorId = SUPPLY_SELECTOR_ID;
    ActionData memory actionData =
      _action(SUPPLY_SELECTOR_ID, abi.encode(address(usdc), 99e6, user), 100e6, 0, 0);

    vm.expectRevert(KSLiquidationProtectionHook.CallDataMismatch.selector);
    _runRescue(_intent(_oneStep(step)), actionData);
  }

  function test_revertsWhenSelectorIsNeitherRepayNorSupply() public {
    bytes4[] memory selectors = new bytes4[](1);
    selectors[0] = bytes4(keccak256('withdraw(address,uint256,address)'));
    IntentData memory intentData =
      _intentWithSelectors(_oneStep(_repayStep()), selectors, address(usdc));
    ActionData memory actionData = _repayAction(205e6, 0, 0);
    actionData.actionSelectorId = 0;

    vm.expectRevert(
      abi.encodeWithSelector(KSLiquidationProtectionHook.UnsupportedSelector.selector, selectors[0])
    );
    _runRescue(intentData, actionData);
  }

  // --- guards: router, one call at a time, the action's call --------------------------------

  function test_revertsWhenCallerIsNotWhitelistedRouter() public {
    IntentData memory intentData = _intent(_oneStep(_repayStep()));
    ActionData memory actionData = _repayAction(205e6, 0, 0);

    vm.expectRevert(
      abi.encodeWithSelector(BaseStatefulHook.NonWhitelistedRouter.selector, address(this))
    );
    hook.beforeExecution(INTENT_HASH, intentData, actionData);
  }

  // One transaction: the hook's call record is transient, and forge 1.8 runs each top-level call
  // as its own transaction by default
  /// forge-config: default.isolate = false
  function test_revertsOnSecondBeforeCheckInOneTransaction() public {
    IntentData memory intentData = _intent(_oneStep(_repayStep()));
    ActionData memory actionData = _repayAction(205e6, 0, 0);

    vm.startPrank(address(router));
    hook.beforeExecution(INTENT_HASH, intentData, actionData);
    vm.expectRevert(KSLiquidationProtectionHook.CallInFlight.selector);
    hook.beforeExecution(INTENT_HASH, intentData, actionData);
    vm.stopPrank();
  }

  // One transaction: the hook's call record is transient, and forge 1.8 runs each top-level call
  // as its own transaction by default
  /// forge-config: default.isolate = false
  function test_revertsAfterCheckWhenActionWasNotCalled() public {
    IntentData memory intentData = _intent(_oneStep(_repayStep()));
    ActionData memory actionData = _repayAction(205e6, 0, 0);

    vm.startPrank(address(router));
    (, bytes memory beforeData) = hook.beforeExecution(INTENT_HASH, intentData, actionData);
    vm.expectRevert(KSLiquidationProtectionHook.ActionNotCalled.selector);
    hook.afterExecution(INTENT_HASH, intentData, beforeData, '');
    vm.stopPrank();
  }

  // One transaction: the hook's call record is transient, and forge 1.8 runs each top-level call
  // as its own transaction by default
  /// forge-config: default.isolate = false
  function test_useCallRevertsForWrongCaller() public {
    IntentData memory intentData = _intent(_oneStep(_repayStep()));
    ActionData memory actionData = _repayAction(205e6, 0, 0);
    vm.prank(address(router));
    hook.beforeExecution(INTENT_HASH, intentData, actionData);

    bytes32 callHash = keccak256(actionData.actionCalldata);
    vm.expectRevert(
      abi.encodeWithSelector(KSLiquidationProtectionHook.UnexpectedCall.selector, callHash)
    );
    hook.useCall(callHash);
  }

  // One transaction: the hook's call record is transient, and forge 1.8 runs each top-level call
  // as its own transaction by default
  /// forge-config: default.isolate = false
  function test_useCallRevertsForWrongHash() public {
    IntentData memory intentData = _intent(_oneStep(_repayStep()));
    ActionData memory actionData = _repayAction(205e6, 0, 0);
    vm.prank(address(router));
    hook.beforeExecution(INTENT_HASH, intentData, actionData);

    bytes32 wrongHash = keccak256('other call');
    vm.prank(address(action));
    vm.expectRevert(
      abi.encodeWithSelector(KSLiquidationProtectionHook.UnexpectedCall.selector, wrongHash)
    );
    hook.useCall(wrongHash);
  }

  function test_useCallRevertsWhenNoCallIsPending() public {
    vm.prank(address(action));
    vm.expectRevert(
      abi.encodeWithSelector(KSLiquidationProtectionHook.UnexpectedCall.selector, bytes32(0))
    );
    hook.useCall(bytes32(0));
  }

  // One transaction: the hook's call record is transient, and forge 1.8 runs each top-level call
  // as its own transaction by default
  /// forge-config: default.isolate = false
  function test_actionCallWithDifferentDataThanRecordedReverts() public {
    IntentData memory intentData = _intent(_oneStep(_repayStep()));
    ActionData memory actionData = _repayAction(205e6, 0, 0);
    vm.prank(address(router));
    hook.beforeExecution(INTENT_HASH, intentData, actionData);

    vm.prank(address(forwarder));
    vm.expectRevert(
      abi.encodeWithSelector(
        KSLiquidationProtectionHook.UnexpectedCall.selector,
        keccak256(abi.encode(address(usdc), uint256(100e6), uint256(2), user))
      )
    );
    action.repay(address(usdc), 100e6, 2, user);
  }

  // --- after-check: restore, leftover, fire limit ------------------------------------------

  function test_revertsWhenHealthFactorNotRaised() public {
    pool.setRepayIsNoop(true);
    IntentData memory intentData = _intent(_oneStep(_repayStep()));

    vm.expectRevert(
      abi.encodeWithSelector(KSLiquidationProtectionHook.HFNotRaised.selector, 1.2e18, 1.2e18)
    );
    _runRescue(intentData, _repayAction(205e6, 0, 0));
  }

  function test_revertsWhenHealthFactorAboveRestoreTolerance() public {
    // Repaying 300 lifts HF to 1.714, above 1.5 plus the 0.01 tolerance
    IntentData memory intentData = _intent(_oneStep(_repayStep()));
    uint256 limit = RESTORE_HF + TOLERANCE;

    vm.expectRevert(
      abi.encodeWithSelector(
        KSLiquidationProtectionHook.HFAboveRestoreLimit.selector, 1_714_285_714_285_714_285, limit
      )
    );
    _runRescue(intentData, _repayAction(300e6, 0, 0));
  }

  function test_revertsWhenWholeDebtIsRepaid() public {
    // HF is the largest uint256 with no debt, which fails the upper bound (TDD 4.3)
    IntentData memory intentData = _intent(_oneStep(_repayStep()));

    vm.expectRevert(
      abi.encodeWithSelector(
        KSLiquidationProtectionHook.HFAboveRestoreLimit.selector,
        type(uint256).max,
        RESTORE_HF + TOLERANCE
      )
    );
    _runRescue(intentData, _repayAction(1000e6, 0, 0));
  }

  function test_restoreToleranceIsInclusive() public {
    // Collateral 1510 at 80% LT: HF 1.208 before; repaying 200 leaves debt 800, HF exactly 1.51
    pool.setCollateral(user, 1510e6);

    _runRescue(_intent(_oneStep(_repayStep())), _repayAction(200e6, 0, 0));
    assertEq(pool.debtOf(user), 800e6);
  }

  function test_revertsWhenFireLimitIsReached() public {
    ProtectionStep memory step = _repayStep();
    step.fireLimit = 1;
    IntentData memory intentData = _intent(_oneStep(step));
    _runRescue(intentData, _repayAction(205e6, 0, 0));
    _pushHealthBackIntoBand();
    vm.warp(START_TIME + MIN_GAP);

    vm.expectRevert(
      abi.encodeWithSelector(KSLiquidationProtectionHook.FireLimitReached.selector, 1)
    );
    _runRescue(intentData, _repayAction(100e6, 0, 0));
  }

  function test_zeroFireLimitMeansUnlimited() public {
    IntentData memory intentData = _intent(_oneStep(_repayStep()));
    for (uint256 i = 0; i < 3; i++) {
      _pushHealthBackIntoBand();
      vm.warp(START_TIME + i * MIN_GAP);
      _runRescue(intentData, _repayAction(10e6, 0, 0));
    }
    (uint256 fireCount,) = hook.getStepRecord(INTENT_HASH, 0);
    assertEq(fireCount, 3);
  }

  // One transaction: the hook's call record is transient, and forge 1.8 runs each top-level call
  // as its own transaction by default
  /// forge-config: default.isolate = false
  function test_revertsWhenActionKeepsTokensBeyondTheCall() public {
    // Arrange: a donation to the action after the before-check stays there
    IntentData memory intentData = _intent(_oneStep(_repayStep()));
    ActionData memory actionData = _repayAction(205e6, 0, 0);
    vm.startPrank(address(router));
    (, bytes memory beforeData) = hook.beforeExecution(INTENT_HASH, intentData, actionData);
    vm.stopPrank();
    usdc.mint(address(action), 1);
    vm.prank(address(forwarder));
    usdc.approve(address(action), type(uint256).max);
    usdc.mint(address(forwarder), actionData.erc20Amounts[0]);

    vm.prank(address(forwarder));
    action.repay(address(usdc), 205e6, 2, user);

    // Act & Assert
    vm.prank(address(router));
    vm.expectRevert(
      abi.encodeWithSelector(KSLiquidationProtectionHook.ActionKeptTokens.selector, 1, 0)
    );
    hook.afterExecution(INTENT_HASH, intentData, beforeData, '');
  }

  // --- helpers -----------------------------------------------------------------------------

  function _oneStep(ProtectionStep memory step)
    internal
    pure
    returns (ProtectionStep[] memory steps)
  {
    steps = new ProtectionStep[](1);
    steps[0] = step;
  }

  /// @dev after a repay HF is 1.509; move debt back so HF is 1.2 again
  function _pushHealthBackIntoBand() internal {
    pool.setDebt(user, 1000e6);
  }

  /// @dev node 0: OR(HF leaf [1.3, 2), HF leaf [0, 1.25))
  function _orBands() internal pure returns (Node[] memory nodes) {
    nodes = new Node[](3);
    uint256[] memory children = new uint256[](2);
    children[0] = 1;
    children[1] = 2;
    nodes[0] = Node({
      operationType: OperationType.OR,
      condition: Condition({conditionType: ConditionType.wrap(0), data: ''}),
      childrenIndexes: children
    });
    nodes[1] = Node({
      operationType: OperationType.AND,
      condition: _hfCondition(1.3e18, 2e18),
      childrenIndexes: new uint256[](0)
    });
    nodes[2] = Node({
      operationType: OperationType.AND,
      condition: _hfCondition(0, 1.25e18),
      childrenIndexes: new uint256[](0)
    });
  }
}
