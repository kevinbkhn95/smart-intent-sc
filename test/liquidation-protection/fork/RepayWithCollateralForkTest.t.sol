// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.0;

import {MockSwapRouter} from '../mocks/MockSwapRouter.sol';
import {BaseForkBase, IPoolWithBorrow, IPriceOracle, IRouterAdmin} from './BaseForkBase.t.sol';

import {KSLiquidationProtectionAction} from 'src/actions/KSLiquidationProtectionAction.sol';
import {
  KSLiquidationProtectionHook
} from 'src/hooks/liquidation-protection/KSLiquidationProtectionHook.sol';
import {
  LiquidationProtectionHookData,
  ProtectionStep,
  TokenBudget
} from 'src/hooks/liquidation-protection/LiquidationProtectionTypes.sol';
import {IKSSmartIntentRouter} from 'src/interfaces/IKSSmartIntentRouter.sol';
import {IAavePool} from 'src/interfaces/aave/IAavePool.sol';
import {
  IKSLiquidationProtectionAction,
  RepayWithCollateralParams
} from 'src/interfaces/actions/IKSLiquidationProtectionAction.sol';
import {ActionData} from 'src/types/ActionData.sol';
import {FeeConfig, FeeInfo} from 'src/types/FeeInfo.sol';
import {IntentData} from 'src/types/IntentData.sol';

import {IKSGenericForwarder} from 'ks-common-sc/src/interfaces/IKSGenericForwarder.sol';

import {IERC20} from 'openzeppelin-contracts/contracts/token/ERC20/IERC20.sol';

/// @notice Repay With Collateral on the live Base router: the page's dry run, its guards, and the
/// leftovers (TDD Repay With Collateral; TDD 2.5). The sale goes through a mock aggregator at the
/// oracle's price; the flash loan is the live FlashLoanAdapter over Morpho Blue.
contract RepayWithCollateralForkTest is BaseForkBase {
  uint256 internal constant RWC_ID = 2;
  uint256 internal constant SLIPPAGE_BPS = 50;
  uint256 internal constant TAKE_BUDGET = 3e18;
  uint256 internal constant CAP = 2e18;
  uint8 internal constant SOURCE_MORPHO = 0;

  address internal aWeth;
  MockSwapRouter internal swapRouter;

  /// @dev the dry run's figures, solved from the position at the fork's prices
  struct Sale {
    uint256 flashAmount; // c: WETH borrowed and sold
    uint256 takeAmount; // p: aWETH taken, fee included
    uint256 fee; // fee in WETH
    uint256 minSaleOut; // USDC
    uint256 expectedOut; // USDC the sale returns at the oracle rate
  }

  function setUp() public override {
    super.setUp();
    _openPosition(5 ether);
    _moveHealthFactorTo(1.2e18);

    aWeth = IAavePool(POOL).getReserveAToken(WETH);
    swapRouter = new MockSwapRouter();
    // The production action names the live aggregator; this one names the mock, on the fork
    saleAction = address(
      new KSLiquidationProtectionAction(
        POOL, address(hook), ROUTER, FLASH_ADAPTER, MORPHO, address(swapRouter)
      )
    );
    vm.prank(admin);
    IRouterAdmin(ROUTER).grantRole(ACTION_CONTRACT_ROLE, saleAction);
    uint256 wethPrice = IPriceOracle(oracle).getAssetPrice(WETH);
    uint256 usdcPrice = IPriceOracle(oracle).getAssetPrice(USDC);
    swapRouter.setRate(wethPrice * 1e6 / usdcPrice);
    deal(USDC, address(swapRouter), 1_000_000e6);

    vm.prank(alice);
    IERC20(aWeth).approve(saleAction, TAKE_BUDGET);
  }

  // --- the page's dry run -------------------------------------------------------------------

  function test_dryRunRepaysWithCollateralAndRestoresHealthFactor() public {
    // Arrange
    uint256 hfBefore = _healthFactor();
    uint256 aBefore = IERC20(aWeth).balanceOf(alice);
    uint256 debtBefore = _usdcDebt();
    Sale memory sale = _solveSale(RESTORE_HF);
    IntentData memory intentData = _saleIntent();
    ActionData memory actionData = _saleAction(sale);

    // Act
    _executeFirst(intentData, actionData);

    // Assert
    uint256 hfAfter = _healthFactor();
    assertGt(hfAfter, hfBefore, 'HF rose');
    assertApproxEqAbs(hfAfter, RESTORE_HF, 0.002e18, 'HF lands at restore-to');
    assertLe(hfAfter, RESTORE_HF + TOLERANCE, 'HF within tolerance');
    uint256 taken = aBefore - IERC20(aWeth).balanceOf(alice);
    assertApproxEqAbs(taken, sale.takeAmount, 2, 'aWETH taken as solved');
    assertEq(
      KSLiquidationProtectionHook(address(hook)).taken(_intentHash(intentData), aWeth),
      taken,
      'hook counts the aTokens taken'
    );
    assertApproxEqAbs(
      debtBefore - _usdcDebt(), sale.expectedOut, 10, 'USDC debt repaid by the sale'
    );
    assertEq(IERC20(WETH).balanceOf(protocolRecipient), sale.fee, 'fee paid to the protocol');
    assertEq(IERC20(WETH).balanceOf(ROUTER), 0, 'router passes the fee on');
  }

  function test_dryRunSplitsTheSaleFeeWithAPartner() public {
    // Arrange: a partner takes 20% of the fee, paid directly (fee mode 0), as the router does
    address partner = makeAddr('partner');
    uint256 partnerShare = 200_000; // of 1e6
    Sale memory sale = _solveSale(RESTORE_HF);
    ActionData memory actionData = _saleAction(sale);
    actionData.feeInfo.partnerFeeConfigs[0] = new FeeConfig[](1);
    actionData.feeInfo.partnerFeeConfigs[0][0] =
      FeeConfig.wrap((partnerShare << 160) | uint256(uint160(partner)));

    // Act
    _executeFirst(_saleIntent(), actionData);

    // Assert
    uint256 partnerFee = sale.fee * partnerShare / 1e6;
    assertGt(partnerFee, 0, 'the partner share is not dust');
    assertEq(IERC20(WETH).balanceOf(partner), partnerFee, 'partner paid its share');
    assertEq(IERC20(WETH).balanceOf(protocolRecipient), sale.fee - partnerFee, 'protocol rest');
    assertEq(IERC20(WETH).balanceOf(ROUTER), 0, 'router passes the whole fee on');
  }

  function test_saleWithTwoPartnerConfigsRevertsInTheRouter() public {
    // Arrange: the after-check returns one token, so the router needs exactly one config list
    Sale memory sale = _solveSale(RESTORE_HF);
    ActionData memory actionData = _saleAction(sale);
    actionData.feeInfo.partnerFeeConfigs = new FeeConfig[][](2);
    IntentData memory intentData = _saleIntent();
    (bytes memory dkSig, bytes memory gdSig) = _actionSigs(intentData, actionData);
    bytes memory userSig = _userSig(intentData);

    // Act & Assert
    vm.expectRevert(bytes4(keccak256('MismatchedArrayLengths()')));
    IKSSmartIntentRouter(ROUTER)
      .executeWithSignedIntent(intentData, userSig, dkSig, guardian, gdSig, actionData);
  }

  function test_dryRunWithAaveLenderPaysThePremiumFromTheSale() public {
    // Arrange: Aave v3 lends at a 5 bps premium, which the take must also cover
    uint256 hfBefore = _healthFactor();
    Sale memory sale = _solveSale(RESTORE_HF, 5);
    RepayWithCollateralParams memory params = _saleParams(sale);
    params.source = 1;
    ActionData memory actionData = _saleAction(sale);
    actionData.actionCalldata = abi.encode(params);

    // Act
    _executeFirst(_saleIntent(), actionData);

    // Assert
    uint256 hfAfter = _healthFactor();
    assertGt(hfAfter, hfBefore, 'HF rose');
    assertLe(hfAfter, RESTORE_HF + TOLERANCE, 'HF within tolerance');
    assertEq(
      IERC20(WETH).balanceOf(saleAction), 0, 'the premium and the loan are repaid from the take'
    );
  }

  function test_dryRunKeepsTokensSentToActionEarlier() public {
    // Arrange: 1 WETH sits in the action before the rescue
    deal(WETH, saleAction, 1 ether);
    Sale memory sale = _solveSale(RESTORE_HF);

    // Act
    _executeFirst(_saleIntent(), _saleAction(sale));

    // Assert: the leftover of the sale is refunded to the user, the earlier 1 WETH stays
    assertEq(IERC20(WETH).balanceOf(saleAction), 1 ether, 'pre-existing WETH stays');
    assertEq(IERC20(USDC).balanceOf(saleAction), 0, 'no USDC kept');
  }

  // --- the sale's own checks, each failing alone ---------------------------------------------

  function test_saleAboveCapReverts() public {
    // Arrange: a cap of 0.1 aWETH is far below the take; the take is measured by a dry run
    Sale memory sale = _solveSale(RESTORE_HF);
    ActionData memory actionData = _saleAction(sale);
    uint256 measured = _measuredTake(_saleIntent(), actionData);
    IntentData memory intentData = _saleIntent();
    intentData.coreData.hookIntentData = _withStepCap(intentData.coreData.hookIntentData, 0.1e18);
    (bytes memory dkSig, bytes memory gdSig) = _actionSigs(intentData, actionData);
    bytes memory userSig = _userSig(intentData);

    // Act & Assert
    vm.expectRevert(
      abi.encodeWithSelector(KSLiquidationProtectionHook.CapExceeded.selector, measured, 0.1e18)
    );
    IKSSmartIntentRouter(ROUTER)
      .executeWithSignedIntent(intentData, userSig, dkSig, guardian, gdSig, actionData);
  }

  function test_saleAboveTakeBudgetReverts() public {
    // Arrange: the take budget is 1 aWETH, below the take the sale makes (measured by a dry run)
    Sale memory sale = _solveSale(RESTORE_HF);
    ActionData memory actionData = _saleAction(sale);
    uint256 measured = _measuredTake(_saleIntent(), actionData);
    IntentData memory intentData = _saleIntentWithBudget(1e18);
    (bytes memory dkSig, bytes memory gdSig) = _actionSigs(intentData, actionData);
    bytes memory userSig = _userSig(intentData);

    // Act & Assert
    vm.expectRevert(
      abi.encodeWithSelector(KSLiquidationProtectionHook.SaleTakesTooMuch.selector, measured, 1e18)
    );
    IKSSmartIntentRouter(ROUTER)
      .executeWithSignedIntent(intentData, userSig, dkSig, guardian, gdSig, actionData);
  }

  function test_saleFeeNotAsSignedReverts() public {
    // Arrange: the fee in the call is one unit off the rate of the take
    Sale memory sale = _solveSale(RESTORE_HF);
    sale.fee = sale.fee + 1;
    IntentData memory intentData = _saleIntent();
    ActionData memory actionData = _saleAction(sale);
    (bytes memory dkSig, bytes memory gdSig) = _actionSigs(intentData, actionData);
    bytes memory userSig = _userSig(intentData);

    // Act & Assert
    vm.expectRevert(
      abi.encodeWithSelector(
        KSLiquidationProtectionHook.FeeMismatch.selector, sale.fee, sale.fee - 1
      )
    );
    IKSSmartIntentRouter(ROUTER)
      .executeWithSignedIntent(intentData, userSig, dkSig, guardian, gdSig, actionData);
  }

  /// @dev runs the rescue once and reads the aTokens the hook measured, then rolls the chain back
  function _measuredTake(IntentData memory intentData, ActionData memory actionData)
    internal
    returns (uint256)
  {
    (bytes memory dkSig, bytes memory gdSig) = _actionSigs(intentData, actionData);
    bytes memory userSig = _userSig(intentData);
    uint256 snapshot = vm.snapshotState();
    IKSSmartIntentRouter(ROUTER)
      .executeWithSignedIntent(intentData, userSig, dkSig, guardian, gdSig, actionData);
    uint256 measured = hook.taken(_intentHash(intentData), aWeth);
    vm.revertToState(snapshot);
    return measured;
  }

  // --- guards -------------------------------------------------------------------------------

  function test_flashLoanCallbackOutsideRescueReverts() public {
    // Arrange: a direct call to the callback, with no loan open
    address[] memory tokens = new address[](1);
    tokens[0] = WETH;
    uint256[] memory amounts = new uint256[](1);
    amounts[0] = 1 ether;
    bytes memory data = abi.encode(_saleParams(Sale(1 ether, 1 ether, 0, 0, 0)));

    // Act & Assert
    vm.expectRevert(KSLiquidationProtectionAction.NotFlashLoanCallback.selector);
    KSLiquidationProtectionAction(saleAction).receiveFlashLoan(tokens, amounts, data);
  }

  function test_saleCalledDirectlyOutsideRescueReverts() public {
    // Arrange
    RepayWithCollateralParams memory params = _saleParams(Sale(1 ether, 1 ether, 0, 0, 0));
    bytes32 callHash = keccak256(abi.encode(params));

    // Act & Assert
    vm.expectRevert(
      abi.encodeWithSelector(KSLiquidationProtectionHook.UnexpectedCall.selector, callHash)
    );
    KSLiquidationProtectionAction(saleAction).repayWithCollateral(params);
  }

  function test_saleThroughForwarderOutsideRescueReverts() public {
    // Arrange: the router holds the forwarder's role, so it is the caller that reaches the action
    RepayWithCollateralParams memory params = _saleParams(Sale(1 ether, 1 ether, 0, 0, 0));
    bytes memory callData = abi.encodePacked(
      IKSLiquidationProtectionAction.repayWithCollateral.selector, abi.encode(params)
    );
    bytes32 callHash = keccak256(abi.encode(params));

    // Act & Assert
    vm.prank(ROUTER);
    vm.expectRevert(
      abi.encodeWithSelector(KSLiquidationProtectionHook.UnexpectedCall.selector, callHash)
    );
    IKSGenericForwarder(FORWARDER).forward(saleAction, callData);
  }

  /// @dev the router's own nonReentrant guard stops the nested execute; the hook never sees it
  function test_secondRescueInsideTheSaleIsStoppedByTheRouterGuard() public {
    // Arrange: the aggregator re-enters the router during the sale, starting a second rescue
    Sale memory sale = _solveSale(RESTORE_HF);
    IntentData memory intentData = _saleIntent();
    ActionData memory actionData = _saleAction(sale);
    (bytes memory dkSig, bytes memory gdSig) = _actionSigs(intentData, actionData);
    bytes memory reenter = abi.encodeCall(
      IKSSmartIntentRouter.execute, (intentData, dkSig, guardian, gdSig, actionData)
    );
    swapRouter.setReenter(ROUTER, reenter);
    bytes memory userSig = _userSig(intentData);

    // Act & Assert: the aggregator's revert reaches the action as SwapFailed, which reverts the rescue
    bytes4 reentrancy = bytes4(keccak256('ReentrancyGuardReentrantCall()'));
    vm.expectRevert(
      abi.encodeWithSelector(
        KSLiquidationProtectionAction.SwapFailed.selector, abi.encodePacked(reentrancy)
      )
    );
    IKSSmartIntentRouter(ROUTER)
      .executeWithSignedIntent(intentData, userSig, dkSig, guardian, gdSig, actionData);
  }

  // --- helpers ------------------------------------------------------------------------------

  function _healthFactor() internal view returns (uint256 hf) {
    (,,,,, hf) = IAavePool(POOL).getUserAccountData(alice);
  }

  function _usdcDebt() internal view returns (uint256) {
    (, uint256 debtBase,,,,) = IAavePool(POOL).getUserAccountData(alice);
    return debtBase * 1e6 / IPriceOracle(oracle).getAssetPrice(USDC);
  }

  function _solveSale(uint256 restoreHF) internal view returns (Sale memory sale) {
    return _solveSale(restoreHF, 0);
  }

  /// @dev c = (T x D - Sigma) / (T - LT / (1 - fee)), in base units, then the WETH amount; the take
  ///      covers the loan with `premiumBps` on top
  function _solveSale(uint256 restoreHF, uint256 premiumBps)
    internal
    view
    returns (Sale memory sale)
  {
    (uint256 collBase, uint256 debtBase,, uint256 lt,,) = IAavePool(POOL).getUserAccountData(alice);
    uint256 sigma = collBase * lt / 1e4;
    uint256 wethPrice = IPriceOracle(oracle).getAssetPrice(WETH);
    uint256 usdcPrice = IPriceOracle(oracle).getAssetPrice(USDC);

    uint256 numerator = restoreHF * debtBase / 1e18 - sigma;
    uint256 ltOverFee = lt * 1e14 * 1e6 / (1e6 - FEE_RATE);
    uint256 denominator = restoreHF - ltOverFee;
    uint256 cBase = numerator * 1e18 / denominator;

    sale.flashAmount = cBase * 1e18 / wethPrice;
    uint256 repayable = sale.flashAmount + sale.flashAmount * premiumBps / 1e4;
    sale.takeAmount = repayable * 1e6 / (1e6 - FEE_RATE) + 1;
    sale.fee = sale.takeAmount * FEE_RATE / 1e6;
    sale.expectedOut = sale.flashAmount * (wethPrice * 1e6 / usdcPrice) / 1e18;
    sale.minSaleOut = sale.expectedOut * (1e4 - SLIPPAGE_BPS) / 1e4;
  }

  function _saleParams(Sale memory sale) internal view returns (RepayWithCollateralParams memory) {
    return RepayWithCollateralParams({
      user: alice,
      collateral: WETH,
      debtAsset: USDC,
      source: SOURCE_MORPHO,
      flashAmount: sale.flashAmount,
      swapData: abi.encodeCall(MockSwapRouter.swap, (WETH, USDC, sale.flashAmount, saleAction)),
      minSaleOut: sale.minSaleOut,
      takeAmount: sale.takeAmount,
      fee: sale.fee
    });
  }

  function _saleIntent() internal view returns (IntentData memory) {
    return _saleIntentWithBudget(TAKE_BUDGET);
  }

  function _saleIntentWithBudget(uint256 budget) internal view returns (IntentData memory) {
    ProtectionStep memory step = _step(uint8(RWC_ID), aWeth, HF_BAND_MAX_FOR_SALE, 0);
    step.maxAmount = CAP;
    TokenBudget[] memory budgets = new TokenBudget[](1);
    budgets[0] = TokenBudget({token: aWeth, amount: budget});
    return _intentWith(step, address(0), 0, budgets, SLIPPAGE_BPS);
  }

  /// @dev the same hook data with the step's cap replaced; the intent is re-signed by the caller
  function _withStepCap(bytes memory hookIntentData, uint256 cap)
    internal
    pure
    returns (bytes memory)
  {
    LiquidationProtectionHookData memory hookData =
      abi.decode(hookIntentData, (LiquidationProtectionHookData));
    hookData.steps[0].maxAmount = cap;
    return abi.encode(hookData);
  }

  function _saleAction(Sale memory sale) internal view returns (ActionData memory data) {
    FeeConfig[][] memory partnerConfigs = new FeeConfig[][](1);
    partnerConfigs[0] = new FeeConfig[](0);
    data.feeInfo =
      FeeInfo({protocolRecipient: protocolRecipient, partnerFeeConfigs: partnerConfigs});
    data.erc20Ids = new uint256[](0);
    data.erc20Amounts = new uint256[](0);
    data.erc721Ids = new uint256[](0);
    data.approvalFlags = 0;
    data.actionSelectorId = RWC_ID;
    data.actionCalldata = abi.encode(_saleParams(sale));
    data.hookActionData = abi.encode(uint256(0), FEE_RATE);
    data.extraData = '';
    data.deadline = block.timestamp + 60;
    data.nonce = 1;
  }

  uint256 internal constant HF_BAND_MAX_FOR_SALE = 1.3e18;
}
