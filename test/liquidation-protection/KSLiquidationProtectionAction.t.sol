// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.0;

import {LiquidationProtectionBase} from './LiquidationProtectionBase.t.sol';

import {KSLiquidationProtectionAction} from 'src/actions/KSLiquidationProtectionAction.sol';
import {
  KSLiquidationProtectionHook
} from 'src/hooks/liquidation-protection/KSLiquidationProtectionHook.sol';
import {ProtectionStep} from 'src/hooks/liquidation-protection/LiquidationProtectionTypes.sol';
import {ActionData} from 'src/types/ActionData.sol';
import {IntentData} from 'src/types/IntentData.sol';

import {KSGenericForwarder} from 'ks-common-sc/src/KSGenericForwarder.sol';

/// @notice Unit tests of the action: refunds, supply, and the hook's call guard
contract KSLiquidationProtectionActionTest is LiquidationProtectionBase {
  function setUp() public override {
    super.setUp();
    _setLeveragedPosition();
  }

  /// @dev a band that holds at any HF, so the manual flows below never fail the before-check
  function _anyHealthStep() internal view returns (ProtectionStep[] memory steps) {
    steps = new ProtectionStep[](1);
    steps[0] = _step(REPAY_SELECTOR_ID, 0, type(uint256).max, 0, START_TIME + 30 days);
  }

  /// @dev runs the before-check and the action call, without the after-check
  function _beforeAndCall(IntentData memory intentData, ActionData memory actionData) internal {
    vm.prank(address(router));
    hook.beforeExecution(INTENT_HASH, intentData, actionData);
    usdc.mint(address(forwarder), actionData.erc20Amounts[0]);
    vm.prank(address(forwarder));
    usdc.approve(address(action), type(uint256).max);
    vm.prank(address(forwarder));
    action.repay(address(usdc), actionData.erc20Amounts[0], 2, user);
  }

  // One transaction: the hook's call record is transient, and forge 1.8 runs each top-level call
  // as its own transaction by default
  /// forge-config: default.isolate = false
  function test_repayRefundsRemainderWhenDebtShrank() public {
    // Arrange: debt 100 while the router pulled 150; the Pool takes 100 and 50 goes back to the user.
    // The whole debt is gone, so the after-check would revert; this checks the action alone.
    pool.setDebt(user, 100e6);
    uint256 userBefore = usdc.balanceOf(user);
    IntentData memory intentData = _intent(_anyHealthStep());

    // Act
    _beforeAndCall(intentData, _repayAction(150e6, 0, 0));

    // Assert
    assertEq(pool.debtOf(user), 0, 'debt cleared');
    assertEq(
      usdc.balanceOf(user),
      userBefore + 50e6,
      'remainder of 50 refunded (no pull from the user in this flow)'
    );
    assertEq(usdc.balanceOf(address(action)), 0, 'action keeps nothing');
  }

  // One transaction: the hook's call record is transient, and forge 1.8 runs each top-level call
  // as its own transaction by default
  /// forge-config: default.isolate = false
  function test_repayKeepsTokensThatWereAlreadyInTheAction() public {
    // Arrange: 7 USDC sit in the action before the rescue; they are not the user's to take back
    usdc.mint(address(action), 7e6);
    pool.setDebt(user, 100e6);

    _beforeAndCall(_intent(_anyHealthStep()), _repayAction(100e6, 0, 0));

    assertEq(usdc.balanceOf(address(action)), 7e6, 'pre-existing balance stays in the action');
  }

  function test_supplyCreditsCollateralForUser() public {
    // Arrange
    ProtectionStep[] memory steps = new ProtectionStep[](1);
    steps[0] = _supplyStep();
    steps[0].actionSelectorId = SUPPLY_SELECTOR_ID;

    // Act
    _runRescue(_intent(steps), _supplyAction(100e6, 0, 0));

    // Assert
    assertEq(pool.collateralOf(user), 1600e6);
    assertEq(usdc.balanceOf(address(action)), 0);
  }

  function test_directRepayWithoutHookAuthorizationReverts() public {
    usdc.mint(address(forwarder), 100e6);

    vm.prank(address(forwarder));
    vm.expectRevert(
      abi.encodeWithSelector(
        KSLiquidationProtectionHook.UnexpectedCall.selector,
        keccak256(abi.encode(address(usdc), uint256(100e6), uint256(2), user))
      )
    );
    action.repay(address(usdc), 100e6, 2, user);
  }

  function test_directSupplyWithoutHookAuthorizationReverts() public {
    usdc.mint(address(forwarder), 100e6);

    vm.prank(address(forwarder));
    vm.expectRevert(
      abi.encodeWithSelector(
        KSLiquidationProtectionHook.UnexpectedCall.selector,
        keccak256(abi.encode(address(usdc), uint256(100e6), user))
      )
    );
    action.supply(address(usdc), 100e6, user);
  }

  // One transaction: the hook's call record is transient, and forge 1.8 runs each top-level call
  // as its own transaction by default
  /// forge-config: default.isolate = false
  function test_repayWithVariableRateOnlyAfterHookAuthorization() public {
    // Arrange: the hook authorizes the call; the action then refuses a non-variable rate mode
    ActionData memory actionData =
      _action(0, abi.encode(address(usdc), 100e6, uint256(1), user), 100e6, 0, 0);
    vm.prank(address(router));
    hook.beforeExecution(INTENT_HASH, _intent(_anyHealthStep()), actionData);
    usdc.mint(address(forwarder), 100e6);

    // Act & Assert
    vm.prank(address(forwarder));
    vm.expectRevert(
      abi.encodeWithSelector(KSLiquidationProtectionAction.InvalidRateMode.selector, 1)
    );
    action.repay(address(usdc), 100e6, 1, user);
  }

  function test_constructorRejectsZeroAddress() public {
    address[6] memory addrs = [
      address(pool),
      address(hook),
      address(router),
      address(flashAdapter),
      makeAddr('morpho'),
      address(swapRouter)
    ];
    for (uint256 i = 0; i < addrs.length; i++) {
      address[6] memory args = addrs;
      args[i] = address(0);
      vm.expectRevert(KSLiquidationProtectionAction.InvalidAddress.selector);
      new KSLiquidationProtectionAction(args[0], args[1], args[2], args[3], args[4], args[5]);
    }
  }

  function test_hookRecordsTolerance() public view {
    assertEq(hook.RESTORE_TOLERANCE(), TOLERANCE);
    assertEq(hook.POOL(), address(pool));
    assertEq(address(action.HOOK()), address(hook));
    assertEq(action.ROUTER(), address(router));
  }

  // --- the action pulls from its caller, so the router's forwarder may change ---------------

  function test_repayStillWorksAfterTheRouterChangesItsForwarder() public {
    // Arrange: the router admin moves to a new forwarder; the action is not redeployed
    router.setForwarder(address(new KSGenericForwarder()));

    // Act
    _runRescue(_intent(_repaySteps()), _repayAction(200e6, FEE_RATE, 0));

    // Assert
    assertEq(pool.debtOf(user), 1000e6 - (200e6 - _feeOf(200e6, FEE_RATE)), 'debt repaid');
    assertEq(usdc.balanceOf(address(action)), 0, 'action keeps nothing');
  }

  function test_repayWorksWhenTheRouterCallsTheActionItself() public {
    // Arrange: a router with no forwarder holds the pull and calls the action directly
    router.setForwarder(address(0));

    // Act
    _runRescue(_intent(_repaySteps()), _repayAction(200e6, FEE_RATE, 0));

    // Assert
    assertEq(pool.debtOf(user), 1000e6 - (200e6 - _feeOf(200e6, FEE_RATE)), 'debt repaid');
    assertEq(usdc.balanceOf(address(router)), 0, 'router keeps nothing');
  }

  function _repaySteps() internal view returns (ProtectionStep[] memory steps) {
    steps = new ProtectionStep[](1);
    steps[0] = _repayStep();
  }
}
