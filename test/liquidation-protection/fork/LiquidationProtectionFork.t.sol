// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.0;

import {BaseForkBase, IPoolWithBorrow, IPriceOracle, IRouterAdmin} from './BaseForkBase.t.sol';

import {
  KSLiquidationProtectionHook
} from 'src/hooks/liquidation-protection/KSLiquidationProtectionHook.sol';
import {ProtectionStep} from 'src/hooks/liquidation-protection/LiquidationProtectionTypes.sol';
import {IKSSmartIntentRouter} from 'src/interfaces/IKSSmartIntentRouter.sol';
import {IAavePool} from 'src/interfaces/aave/IAavePool.sol';
import {
  IKSLiquidationProtectionAction
} from 'src/interfaces/actions/IKSLiquidationProtectionAction.sol';
import {ActionData} from 'src/types/ActionData.sol';
import {IntentData} from 'src/types/IntentData.sol';

import {KSGenericForwarder} from 'ks-common-sc/src/KSGenericForwarder.sol';
import {IKSGenericForwarder} from 'ks-common-sc/src/interfaces/IKSGenericForwarder.sol';

import {IERC20} from 'openzeppelin-contracts/contracts/token/ERC20/IERC20.sol';

/// @notice Rescues through the live Base router with a real Aave v3 position (TDD 4.2)
contract LiquidationProtectionForkTest is BaseForkBase {
  uint256 internal constant HF_BAND_MAX = 1.3e18;

  function setUp() public override {
    super.setUp();
    _openPosition(5 ether);
    _fundUser(USDC, 100_000e6);
    _moveHealthFactorTo(1.2e18);
  }

  function _healthFactor() internal view returns (uint256 hf) {
    (,,,,, hf) = IAavePool(POOL).getUserAccountData(alice);
  }

  function _repayIntent(uint256 budget) internal view returns (IntentData memory) {
    return _intent(_step(REPAY_ID, USDC, HF_BAND_MAX, 0), USDC, budget);
  }

  /// @dev the pull for a repay of `net` USDC, grossed up for the fee
  function _pullFor(uint256 net) internal pure returns (uint256) {
    return net * 1e6 / (1e6 - FEE_RATE) + 1;
  }

  // --- scenarios ----------------------------------------------------------------------------

  function test_repayRescueRestoresHealthFactorThroughLiveRouter() public {
    // Arrange
    uint256 hfBefore = _healthFactor();
    IntentData memory intentData = _repayIntent(10_000e6);
    bytes32 intentHash = _intentHash(intentData);
    uint256 pull = _pullFor(_repayNet(RESTORE_HF));

    // Act
    vm.expectEmit(true, true, false, false, address(hook));
    emit KSLiquidationProtectionHook.Rescued(intentHash, 0, 0, 0, 0);
    _executeFirst(intentData, _repayAction(pull, 1, 0));

    // Assert
    uint256 hfAfter = _healthFactor();
    assertGt(hfAfter, hfBefore, 'HF rose');
    assertGe(hfAfter, RESTORE_HF, 'HF reached restore-to');
    assertLe(hfAfter, RESTORE_HF + TOLERANCE, 'HF within tolerance');
    assertEq(
      IKSSmartIntentRouter(ROUTER).erc20Allowances(intentHash, USDC),
      10_000e6 - pull,
      'budget counts the whole pull'
    );
    assertEq(IERC20(USDC).balanceOf(protocolRecipient), pull * FEE_RATE / 1e6, 'fee to protocol');
    assertEq(IERC20(USDC).balanceOf(FORWARDER), 0, 'forwarder holds nothing');
    (uint256 fireCount, uint256 lastFiredAt) = hook.getStepRecord(intentHash, 0);
    assertEq(fireCount, 1, 'one fire recorded');
    assertEq(lastFiredAt, block.timestamp, 'fire time recorded');
  }

  function test_repayStillWorksAfterTheRouterChangesItsForwarder() public {
    // Arrange: the router admin moves to a new forwarder; the action pulls from its caller, so it
    // needs no redeploy (review, 7 Dec 2026)
    KSGenericForwarder newForwarder = new KSGenericForwarder();
    vm.prank(admin);
    IRouterAdmin(ROUTER).updateForwarder(address(newForwarder));
    uint256 hfBefore = _healthFactor();
    uint256 pull = _pullFor(_repayNet(RESTORE_HF));

    // Act
    _executeFirst(_repayIntent(10_000e6), _repayAction(pull, 1, 0));

    // Assert
    uint256 hfAfter = _healthFactor();
    assertGt(hfAfter, hfBefore, 'HF rose');
    assertLe(hfAfter, RESTORE_HF + TOLERANCE, 'HF within tolerance');
    assertEq(IERC20(USDC).balanceOf(address(newForwarder)), 0, 'new forwarder holds nothing');
    assertEq(IERC20(USDC).balanceOf(address(action)), 0, 'action holds nothing');
  }

  function test_secondRescueUsesExecuteAndHonoursMinGap() public {
    // Arrange: a first rescue, then the price falls again
    IntentData memory intentData = _repayIntent(10_000e6);
    _executeFirst(intentData, _repayAction(_pullFor(_repayNet(RESTORE_HF)), 1, 0));
    _moveHealthFactorTo(1.2e18);
    uint256 pull = _pullFor(_repayNet(RESTORE_HF));

    // Act & Assert: inside the gap, the hook refuses
    ActionData memory tooSoon = _repayAction(pull, 2, 0);
    (bytes memory dkSig, bytes memory gdSig) = _executeArgs(intentData, tooSoon);
    vm.expectRevert(
      abi.encodeWithSelector(
        KSLiquidationProtectionHook.MinGapNotElapsed.selector, block.timestamp, MIN_GAP
      )
    );
    IKSSmartIntentRouter(ROUTER).execute(intentData, dkSig, guardian, gdSig, tooSoon);

    // Act: once the gap has passed, the rescue fires again
    vm.warp(block.timestamp + MIN_GAP);
    _execute(intentData, _repayAction(pull, 3, 0));

    (uint256 fireCount,) = hook.getStepRecord(_intentHash(intentData), 0);
    assertEq(fireCount, 2, 'two fires');
    assertLe(_healthFactor(), RESTORE_HF + TOLERANCE);
  }

  function test_fireLimitStopsRescueAfterLimit() public {
    // Arrange: a one-fire step
    IntentData memory intentData = _intent(_step(REPAY_ID, USDC, HF_BAND_MAX, 1), USDC, 10_000e6);
    _executeFirst(intentData, _repayAction(_pullFor(_repayNet(RESTORE_HF)), 1, 0));
    _moveHealthFactorTo(1.2e18);
    vm.warp(block.timestamp + MIN_GAP);

    // Act & Assert
    ActionData memory second = _repayAction(_pullFor(_repayNet(RESTORE_HF)), 2, 0);
    (bytes memory dkSig, bytes memory gdSig) = _executeArgs(intentData, second);
    vm.expectRevert(
      abi.encodeWithSelector(KSLiquidationProtectionHook.FireLimitReached.selector, 1)
    );
    IKSSmartIntentRouter(ROUTER).execute(intentData, dkSig, guardian, gdSig, second);
  }

  function test_topUpRescueSuppliesWethThroughLiveRouter() public {
    // Arrange: WETH is the funding token; a top-up of WETH to restore HF
    deal(WETH, alice, 2 ether);
    vm.prank(alice);
    IERC20(WETH).approve(ROUTER, type(uint256).max);
    uint256 net = _topUpNet(RESTORE_HF);
    uint256 pull = net * 1e6 / (1e6 - FEE_RATE) + 1;
    IntentData memory intentData = _intent(_step(SUPPLY_ID, WETH, HF_BAND_MAX, 0), WETH, 2 ether);
    uint256 hfBefore = _healthFactor();

    // Act
    _executeFirst(intentData, _supplyAction(pull, 1, 0));

    // Assert
    uint256 hfAfter = _healthFactor();
    assertGt(hfAfter, hfBefore);
    assertGe(hfAfter, RESTORE_HF);
    assertLe(hfAfter, RESTORE_HF + TOLERANCE);
  }

  function test_wholeDebtRepayRevertsOnLiveRouter() public {
    // Arrange: repaying at least the whole USDC debt clears it, and HF becomes the max uint256
    IntentData memory intentData = _repayIntent(100_000e6);
    (, uint256 debtBase,,,,) = IAavePool(POOL).getUserAccountData(alice);
    uint256 debtUsdc = debtBase * 1e6 / _usdcPrice() + 1e6;
    ActionData memory actionData = _repayAction(_pullFor(debtUsdc), 1, 0);

    // Act & Assert
    (bytes memory dkSig, bytes memory gdSig) = _actionSigs(intentData, actionData);
    bytes memory userSig = _userSig(intentData);
    vm.expectRevert(
      abi.encodeWithSelector(
        KSLiquidationProtectionHook.HFAboveRestoreLimit.selector,
        type(uint256).max,
        RESTORE_HF + TOLERANCE
      )
    );
    IKSSmartIntentRouter(ROUTER)
      .executeWithSignedIntent(intentData, userSig, dkSig, guardian, gdSig, actionData);
  }

  function test_rescueOutsideBandRevertsOnLiveRouter() public {
    // Arrange: HF 1.4 is above the band's max of 1.3
    _moveHealthFactorTo(1.4e18);
    IntentData memory intentData = _repayIntent(10_000e6);

    // Act & Assert
    ActionData memory actionData = _repayAction(_pullFor(_repayNet(RESTORE_HF)), 1, 0);
    (bytes memory dkSig, bytes memory gdSig) = _actionSigs(intentData, actionData);
    bytes memory userSig = _userSig(intentData);
    vm.expectRevert(abi.encodeWithSelector(KSLiquidationProtectionHook.StepNotDue.selector, 0));
    IKSSmartIntentRouter(ROUTER)
      .executeWithSignedIntent(intentData, userSig, dkSig, guardian, gdSig, actionData);
  }

  function test_actionCalledOutsideRescueReverts() public {
    // Arrange: a direct call to the action with no recorded rescue
    bytes memory callData = abi.encode(USDC, 1e6, uint256(2), alice);
    bytes32 callHash = keccak256(callData);
    vm.prank(alice);
    IERC20(USDC).approve(address(action), type(uint256).max);

    // Act & Assert
    vm.expectRevert(
      abi.encodeWithSelector(KSLiquidationProtectionHook.UnexpectedCall.selector, callHash)
    );
    action.repay(USDC, 1e6, 2, alice);
  }

  function test_liveForwarderRefusesCallersWithoutItsRole() public {
    // The live forwarder gates forward() by a role that only the router holds (TDD finding)
    bytes memory callData = abi.encodePacked(
      IKSLiquidationProtectionAction.repay.selector, abi.encode(USDC, 1e6, uint256(2), alice)
    );
    vm.expectRevert(
      abi.encodeWithSignature(
        'AccessControlUnauthorizedAccount(address,bytes32)',
        address(this),
        bytes32(0x8429d542926e6695b59ac6fbdcd9b37e8b1aeb757afab06ab60b1bb5878c3b49)
      )
    );
    IKSGenericForwarder(FORWARDER).forward(address(action), callData);
  }

  function test_actionRoleIsOnActionAndNotOnPool() public view {
    assertTrue(IRouterAdmin(ROUTER).hasRole(ACTION_CONTRACT_ROLE, address(action)));
    assertFalse(IRouterAdmin(ROUTER).hasRole(ACTION_CONTRACT_ROLE, POOL));
  }

  // --- helpers -----------------------------------------------------------------------------

  function _usdcPrice() internal view returns (uint256) {
    return IPriceOracle(oracle).getAssetPrice(USDC);
  }

  /// @dev WETH top-up: a = (T x D - Sigma) / LT, converted at the WETH oracle price, plus the buffer
  function _topUpNet(uint256 restoreHF) internal view returns (uint256) {
    (uint256 collBase, uint256 debtBase,, uint256 lt,,) = IAavePool(POOL).getUserAccountData(alice);
    uint256 sigma = collBase * lt / 1e4;
    uint256 addBase = (restoreHF * debtBase / 1e18 - sigma) * 1e4 / lt;
    return addBase * 1e18 / IPriceOracle(oracle).getAssetPrice(WETH) * 1001 / 1000 + 1;
  }
}

/// @notice The refund case: a second debt keeps HF finite once the USDC debt is repaid (TDD 2.5)
contract LiquidationProtectionRefundForkTest is BaseForkBase {
  function setUp() public override {
    super.setUp();
    _fundUser(USDC, 100_000e6);
  }

  function test_refundReturnsTheSurplusWhenUserShrankTheDebt() public {
    // Arrange: 5 WETH; USDC debt 0.25 Sigma and WETH debt 0.7 Sigma, so HF is about 1.19
    uint256 collateral = 5 ether;
    (uint256 usdcBorrowed) = _openTwoDebtPosition(collateral);
    uint256 net = _repayNet(RESTORE_HF);
    uint256 pull = _pullFor(net);

    // The user repays most of the USDC debt by hand after the worker sized the rescue
    uint256 remaining = usdcBorrowed / 20;
    vm.startPrank(alice);
    IERC20(USDC).approve(POOL, type(uint256).max);
    IAavePool(POOL).repay(USDC, usdcBorrowed - remaining, 2, alice);
    vm.stopPrank();
    uint256 walletBefore = IERC20(USDC).balanceOf(alice);
    uint256 fee = pull * FEE_RATE / 1e6;

    // Act: the Pool takes only `remaining`; the rest of the pull must come back
    _executeFirst(_repayIntent(100_000e6), _repayAction(pull, 1, 0));

    // Assert
    assertEq(IERC20(USDC).balanceOf(address(action)), 0, 'action keeps nothing');
    assertApproxEqAbs(
      IERC20(USDC).balanceOf(alice), walletBefore - fee - remaining, 10, 'surplus refunded'
    );
    uint256 hf = _healthFactor();
    assertGt(hf, 1e18);
    assertLe(hf, RESTORE_HF + TOLERANCE, 'HF within tolerance with WETH debt left');
  }

  function _repayIntent(uint256 budget) internal view returns (IntentData memory) {
    return _intent(_step(REPAY_ID, USDC, 1.5e18, 0), USDC, budget);
  }

  function _healthFactor() internal view returns (uint256 hf) {
    (,,,,, hf) = IAavePool(POOL).getUserAccountData(alice);
  }

  function _openTwoDebtPosition(uint256 wethAmount) internal returns (uint256 usdcBorrowed) {
    deal(WETH, alice, wethAmount);
    vm.startPrank(alice);
    IERC20(WETH).approve(POOL, type(uint256).max);
    IAavePool(POOL).supply(WETH, wethAmount, alice, 0);
    vm.stopPrank();
    (uint256 collBase,,, uint256 lt,,) = IAavePool(POOL).getUserAccountData(alice);
    uint256 sigma = collBase * lt / 1e4;

    _borrowBase(WETH, sigma * 70 / 100, 18);
    usdcBorrowed = _borrowBase(USDC, sigma * 25 / 100, 6);
  }

  function _borrowBase(address asset, uint256 baseAmount, uint8 decimals)
    internal
    returns (uint256 amount)
  {
    amount = baseAmount * (10 ** decimals) / IPriceOracle(oracle).getAssetPrice(asset);
    vm.prank(alice);
    IPoolWithBorrow(POOL).borrow(asset, amount, 2, 0, alice);
  }

  /// @dev pull for a repay of `net` USDC, grossed up for the fee
  function _pullFor(uint256 net) internal pure returns (uint256) {
    return net * 1e6 / (1e6 - FEE_RATE) + 1;
  }
}
