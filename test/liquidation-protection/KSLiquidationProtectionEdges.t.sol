// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {LiquidationProtectionBase} from './LiquidationProtectionBase.t.sol';

import {
  KSLiquidationProtectionHook
} from 'src/hooks/liquidation-protection/KSLiquidationProtectionHook.sol';
import {
  LiquidationProtectionHookData,
  ProtectionStep
} from 'src/hooks/liquidation-protection/LiquidationProtectionTypes.sol';
import {ERC20Data} from 'src/types/ERC20Data.sol';
import {IntentData} from 'src/types/IntentData.sol';

/// @notice Boundary tests of the pull checks: each limit passes at the limit and fails one past it
contract KSLiquidationProtectionEdgesTest is LiquidationProtectionBase {
  /// @dev HF after a 205 repay of the 1500/1000 position, rounded down as the hook reads it
  uint256 internal constant HF_AFTER_REPAY_205 = 1_509_433_962_264_150_943;
  uint256 internal constant PULL = 205e6;

  function setUp() public override {
    super.setUp();
    _setLeveragedPosition();
  }

  // --- HF band --------------------------------------------------------------------------------

  function test_hfExactlyAtBandMinIsDue() public {
    // The position's HF is exactly 1.2, the band's minimum
    ProtectionStep memory step =
      _step(REPAY_SELECTOR_ID, 1.2e18, HF_BAND_MAX, 0, START_TIME + 1 days);

    _runRescue(_intent(_oneStep(step)), _repayAction(PULL, 0, 0));
    assertEq(pool.debtOf(user), 795e6, 'rescue ran at the minimum');
  }

  function test_hfOneWeiBelowBandMinIsNotDue() public {
    ProtectionStep memory step =
      _step(REPAY_SELECTOR_ID, 1.2e18 + 1, HF_BAND_MAX, 0, START_TIME + 1 days);

    vm.expectRevert(abi.encodeWithSelector(KSLiquidationProtectionHook.StepNotDue.selector, 0));
    _runRescue(_intent(_oneStep(step)), _repayAction(PULL, 0, 0));
  }

  // --- time window ----------------------------------------------------------------------------

  function test_timeWindowStartIsInclusive() public {
    ProtectionStep memory step =
      _step(REPAY_SELECTOR_ID, 0, HF_BAND_MAX, START_TIME, START_TIME + 1 days);

    _runRescue(_intent(_oneStep(step)), _repayAction(PULL, 0, 0));
    assertEq(pool.debtOf(user), 795e6, 'rescue ran at the window start');
  }

  function test_timeWindowEndIsInclusive() public {
    ProtectionStep memory step =
      _step(REPAY_SELECTOR_ID, 0, HF_BAND_MAX, START_TIME - 1 days, START_TIME);

    _runRescue(_intent(_oneStep(step)), _repayAction(PULL, 0, 0));
    assertEq(pool.debtOf(user), 795e6, 'rescue ran at the window end');
  }

  function test_timeOneSecondBeforeWindowIsNotDue() public {
    ProtectionStep memory step =
      _step(REPAY_SELECTOR_ID, 0, HF_BAND_MAX, START_TIME + 1, START_TIME + 1 days);

    vm.expectRevert(abi.encodeWithSelector(KSLiquidationProtectionHook.StepNotDue.selector, 0));
    _runRescue(_intent(_oneStep(step)), _repayAction(PULL, 0, 0));
  }

  function test_timeOneSecondAfterWindowIsNotDue() public {
    ProtectionStep memory step =
      _step(REPAY_SELECTOR_ID, 0, HF_BAND_MAX, START_TIME - 1 days, START_TIME - 1);

    vm.expectRevert(abi.encodeWithSelector(KSLiquidationProtectionHook.StepNotDue.selector, 0));
    _runRescue(_intent(_oneStep(step)), _repayAction(PULL, 0, 0));
  }

  // --- fee ------------------------------------------------------------------------------------

  function test_feeRateAtCapPasses() public {
    _runRescue(_intent(_oneStep(_repayStep())), _repayAction(PULL, MAX_FEE_RATE, 0));
    assertEq(usdc.balanceOf(protocolRecipient), _feeOf(PULL, MAX_FEE_RATE), 'fee at the cap');
  }

  function test_feeRateOneAboveCapReverts() public {
    vm.expectRevert(
      abi.encodeWithSelector(
        KSLiquidationProtectionHook.FeeRateTooHigh.selector, MAX_FEE_RATE + 1, MAX_FEE_RATE
      )
    );
    _runRescue(_intent(_oneStep(_repayStep())), _repayAction(PULL, MAX_FEE_RATE + 1, 0));
  }

  // --- restore limit --------------------------------------------------------------------------

  function test_hfAtRestoreLimitPasses() public {
    // The restore-to plus the tolerance equals the HF the repay leaves, exactly
    ProtectionStep memory step = _repayStep();
    step.restoreHF = HF_AFTER_REPAY_205 - TOLERANCE;

    _runRescue(_intent(_oneStep(step)), _repayAction(PULL, 0, 0));
    assertEq(pool.debtOf(user), 795e6, 'restore limit inclusive');
  }

  function test_hfOneWeiAboveRestoreLimitReverts() public {
    ProtectionStep memory step = _repayStep();
    step.restoreHF = HF_AFTER_REPAY_205 - TOLERANCE - 1;

    vm.expectRevert(
      abi.encodeWithSelector(
        KSLiquidationProtectionHook.HFAboveRestoreLimit.selector,
        HF_AFTER_REPAY_205,
        HF_AFTER_REPAY_205 - 1
      )
    );
    _runRescue(_intent(_oneStep(step)), _repayAction(PULL, 0, 0));
  }

  // --- budget share ---------------------------------------------------------------------------

  function test_pullAtExactShareLimitPasses() public {
    // A 50% share of the 1000 budget is 500; a pull of 500 leaves HF 2.4, so the restore-to is 3
    ProtectionStep memory step = _repayStep();
    step.cumBudgetBps = 5000;
    step.restoreHF = 3e18;

    _runRescue(_intent(_oneStep(step)), _repayAction(500e6, 0, 0));
    assertEq(router.erc20Allowances(INTENT_HASH, address(usdc)), BUDGET - 500e6, 'share used');
  }

  function test_pullOneUnitOverShareLimitReverts() public {
    ProtectionStep memory step = _repayStep();
    step.cumBudgetBps = 5000;
    step.restoreHF = 3e18;

    vm.expectRevert(
      abi.encodeWithSelector(
        KSLiquidationProtectionHook.BudgetShareExceeded.selector, 500e6 + 1, 500e6
      )
    );
    _runRescue(_intent(_oneStep(step)), _repayAction(500e6 + 1, 0, 0));
  }

  // --- signed data the hook refuses with a clear error (review, 7 Dec 2026) ------------

  function test_revertsWhenMarketIdIsSet() public {
    IntentData memory intentData = _intent(_oneStep(_repayStep()));
    LiquidationProtectionHookData memory hookData =
      abi.decode(intentData.coreData.hookIntentData, (LiquidationProtectionHookData));
    hookData.marketId = bytes32(uint256(1));
    intentData.coreData.hookIntentData = abi.encode(hookData);

    vm.expectRevert(
      abi.encodeWithSelector(
        KSLiquidationProtectionHook.UnknownMarket.selector, bytes32(uint256(1))
      )
    );
    _runRescue(intentData, _repayAction(PULL, 0, 0));
  }

  function test_revertsWhenBudgetShareIsAboveTheWholeBudget() public {
    ProtectionStep memory step = _repayStep();
    step.cumBudgetBps = 10_001;

    vm.expectRevert(
      abi.encodeWithSelector(KSLiquidationProtectionHook.InvalidBudgetShare.selector, 10_001)
    );
    _runRescue(_intent(_oneStep(step)), _repayAction(PULL, 0, 0));
  }

  function test_budgetShareOfTheWholeBudgetPasses() public {
    ProtectionStep memory step = _repayStep();
    step.cumBudgetBps = 10_000;

    _runRescue(_intent(_oneStep(step)), _repayAction(PULL, 0, 0));
    assertEq(pool.debtOf(user), 795e6, 'repaid under a 100% share');
  }

  function test_revertsWhenTheFundingTokenIsListedTwiceWithAnotherBudget() public {
    // Arrange: USDC is listed with 500 and with 1000; the router keeps one allowance per token,
    // set from the last entry, so the step's entry (500) is below what the router allows (1000)
    ProtectionStep memory step = _repayStep();
    step.cumBudgetBps = 5000;
    IntentData memory intentData = _intent(_oneStep(step));
    ERC20Data[] memory erc20Data = new ERC20Data[](2);
    erc20Data[0] = ERC20Data({token: address(usdc), amount: 500e6, permitData: ''});
    erc20Data[1] = ERC20Data({token: address(usdc), amount: BUDGET, permitData: ''});
    intentData.tokenData.erc20Data = erc20Data;

    vm.expectRevert(
      abi.encodeWithSelector(
        KSLiquidationProtectionHook.AllowanceAboveBudget.selector, address(usdc), BUDGET, 500e6
      )
    );
    _runRescue(intentData, _repayAction(PULL, 0, 0));
  }

  function test_restoreToAtTheLargestHealthFactorDoesNotOverflow() public {
    // Arrange: a restore-to of max uint256 asks for the whole debt; Aave then reports HF as max
    ProtectionStep memory step = _repayStep();
    step.restoreHF = type(uint256).max;

    _runRescue(_intent(_oneStep(step)), _repayAction(1000e6, 0, 0));
    assertEq(pool.debtOf(user), 0, 'whole debt repaid, as signed');
  }

  // --- fuzz ----------------------------------------------------------------------------------

  /// @dev pulls up to 600 keep HF rising and under a restore-to of 3, so the share is the only
  ///      check that can fail
  function testFuzz_pullIsHeldToTheBudgetShare(uint256 pull, uint256 shareBps) public {
    pull = bound(pull, 1e6, 600e6);
    shareBps = bound(shareBps, 1, 10_000);
    ProtectionStep memory step = _repayStep();
    step.cumBudgetBps = uint16(shareBps);
    step.restoreHF = 3e18;
    uint256 shareLimit = BUDGET * shareBps / 10_000;

    if (pull > shareLimit) {
      vm.expectRevert(
        abi.encodeWithSelector(
          KSLiquidationProtectionHook.BudgetShareExceeded.selector, pull, shareLimit
        )
      );
    }
    _runRescue(_intent(_oneStep(step)), _repayAction(pull, 0, 0));
  }

  function _oneStep(ProtectionStep memory step)
    internal
    pure
    returns (ProtectionStep[] memory steps)
  {
    steps = new ProtectionStep[](1);
    steps[0] = step;
  }
}
