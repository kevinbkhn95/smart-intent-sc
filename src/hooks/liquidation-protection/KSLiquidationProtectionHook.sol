// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {BaseStatefulHook} from '../base/BaseStatefulHook.sol';
import {LiquidationProtectionConditions} from './LiquidationProtectionConditions.sol';
import {
  LiquidationProtectionHookData,
  ProtectionStep,
  TokenBudget
} from './LiquidationProtectionTypes.sol';

import {IKSSmartIntentRouter} from '../../interfaces/IKSSmartIntentRouter.sol';
import {IAaveAddressesProvider} from '../../interfaces/aave/IAaveAddressesProvider.sol';
import {IAavePool} from '../../interfaces/aave/IAavePool.sol';
import {IAavePriceOracle} from '../../interfaces/aave/IAavePriceOracle.sol';
import {
  IKSLiquidationProtectionAction,
  RepayWithCollateralParams
} from '../../interfaces/actions/IKSLiquidationProtectionAction.sol';
import {
  IKSLiquidationProtectionHook
} from '../../interfaces/hooks/IKSLiquidationProtectionHook.sol';
import {IKSSmartIntentHook} from '../../interfaces/hooks/IKSSmartIntentHook.sol';

import {ActionData} from '../../types/ActionData.sol';
import {IntentData} from '../../types/IntentData.sol';

import {TokenHelper} from 'ks-common-sc/src/libraries/token/TokenHelper.sol';

import {
  IERC20Metadata
} from 'openzeppelin-contracts/contracts/token/ERC20/extensions/IERC20Metadata.sol';

/**
 * @title KSLiquidationProtectionHook
 * @notice Checks each Liquidation Protection rescue on the Smart Intent router (TDD 2.5)
 * @dev Immutable, no owner. The restore-to tolerance is fixed at deployment (TDD 4.3). A step that
 *      names repayWithCollateral is checked as a sale (Repay With Collateral page); the others pull
 *      a token from the wallet.
 */
contract KSLiquidationProtectionHook is BaseStatefulHook, IKSLiquidationProtectionHook {
  using TokenHelper for address;

  error UnknownPool(address venue);
  error InvalidStepId(uint256 stepId);
  error StepNotDue(uint256 stepId);
  error ActionSelectorMismatch(uint256 actionSelectorId, uint256 stepActionSelectorId);
  error TokenMismatch(address token, address stepToken);
  error CapExceeded(uint256 pull, uint256 maxAmount);
  error BudgetShareExceeded(uint256 spentPlusPull, uint256 shareLimit);
  error FeeRateTooHigh(uint256 feeRate, uint256 maxFeeRate);
  error FeeMismatch(uint256 fee, uint256 expectedFee);
  error UnsupportedSelector(bytes4 selector);
  error CallDataMismatch();
  error MinGapNotElapsed(uint256 lastFiredAt, uint256 minGap);
  error CallInFlight();
  error ActionNotCalled();
  error UnexpectedCall(bytes32 callHash);
  error HFNotRaised(uint256 hfBefore, uint256 hfAfter);
  error HFAboveRestoreLimit(uint256 hfAfter, uint256 limit);
  error ActionKeptTokens(uint256 balance, uint256 balanceBefore);
  error FireLimitReached(uint256 fireCount);
  error UnknownTakeBudget(address aToken);
  error SaleTakesTooMuch(uint256 taken, uint256 limit);
  error SaleFeeNotReceived(uint256 received, uint256 fee);
  error SalePriceBelowFloor(uint256 value, uint256 floor);
  error SaleShareExceeded(uint256 spent, uint256 shareLimit);
  error UnknownMarket(bytes32 marketId);
  error InvalidSlippage(uint256 maxSlippageBps);
  error InvalidBudgetShare(uint256 cumBudgetBps);
  error AllowanceAboveBudget(address token, uint256 allowance, uint256 budget);

  event Rescued(
    bytes32 indexed intentHash,
    uint256 indexed stepId,
    uint256 amount,
    uint256 hfBefore,
    uint256 hfAfter
  );

  uint256 public constant FEE_DENOMINATOR = 1_000_000;
  uint256 public constant BPS_DENOMINATOR = 10_000;
  uint256 internal constant FEE_CAP_SHIFT = 128;
  uint256 internal constant FIRE_COUNT_MASK = 0xff;
  uint256 internal constant LAST_FIRED_SHIFT = 8;

  /// @notice how far above a step's restore-to HF the HF after a rescue may land
  uint256 public immutable RESTORE_TOLERANCE;

  /// @notice the one Aave v3 Pool this hook checks
  /// @dev the action must act on the same Pool; the deploy script checks both against its config
  address public immutable POOL;

  /// @notice packed fire count (low 8 bits) and last fire time, per intent and step
  mapping(bytes32 intentHash => mapping(uint256 stepId => uint256 packed)) public stepRecord;

  /// @notice aTokens taken so far by Repay With Collateral, per intent
  mapping(bytes32 intentHash => mapping(address aToken => uint256 taken)) public taken;

  /// @dev the action call the before-check allowed in this transaction; cleared by useCall
  address transient pendingAction;
  bytes32 transient pendingCallHash;

  /// @dev the sale's snapshot, taken in the before-check
  struct SaleData {
    bool isSale;
    address collateral;
    address debtAsset;
    uint256 fee;
    uint256 maxAmount;
    uint256 budget;
    uint16 cumBudgetBps;
    uint256 maxSlippageBps;
    uint256 routerCollateralBefore;
    uint256 actionCollateralBefore;
    uint256 actionDebtBefore;
  }

  /// @dev state carried from the before-check to the after-check
  struct BeforeData {
    bytes32 intentHash;
    uint256 stepId;
    address venue;
    address mainAddress;
    address token;
    address action;
    uint256 pull;
    uint256 hfBefore;
    uint256 restoreHF;
    uint8 fireLimit;
    uint256 actionBalanceBefore;
    SaleData sale;
  }

  constructor(address[] memory initialRouters, address pool, uint256 restoreTolerance)
    BaseStatefulHook(initialRouters)
  {
    POOL = pool;
    RESTORE_TOLERANCE = restoreTolerance;
  }

  modifier checkTokenLengths(ActionData calldata actionData) override {
    require(actionData.erc721Ids.length == 0, InvalidTokenData());
    _;
  }

  /// @inheritdoc IKSSmartIntentHook
  function beforeExecution(
    bytes32 intentHash,
    IntentData calldata intentData,
    ActionData calldata actionData
  )
    external
    override
    onlyWhitelistedRouter
    checkTokenLengths(actionData)
    returns (uint256[] memory fees, bytes memory beforeExecutionData)
  {
    (LiquidationProtectionHookData memory hookData, uint256 stepId, uint256 feeRate) =
      _decodeRequest(intentData, actionData);
    ProtectionStep memory step = hookData.steps[stepId];
    require(
      actionData.actionSelectorId == step.actionSelectorId,
      ActionSelectorMismatch(actionData.actionSelectorId, step.actionSelectorId)
    );
    require(step.cumBudgetBps <= BPS_DENOMINATOR, InvalidBudgetShare(step.cumBudgetBps));

    bytes4 selector = intentData.coreData.actionSelectors[actionData.actionSelectorId];
    if (selector == IKSLiquidationProtectionAction.repayWithCollateral.selector) {
      return _beforeSale(intentHash, intentData, actionData, hookData, step, stepId, feeRate);
    }
    return _beforePull(intentHash, intentData, actionData, hookData, step, stepId, feeRate);
  }

  /// @inheritdoc IKSSmartIntentHook
  function afterExecution(
    bytes32,
    IntentData calldata,
    bytes calldata beforeExecutionData,
    bytes calldata actionResult
  )
    external
    override
    onlyWhitelistedRouter
    returns (
      address[] memory tokens,
      uint256[] memory fees,
      uint256[] memory amounts,
      address recipient
    )
  {
    require(pendingAction == address(0), ActionNotCalled());

    BeforeData memory data = abi.decode(beforeExecutionData, (BeforeData));
    uint256 hfAfter = _readHealthFactor(data.venue, data.mainAddress);
    _checkRestored(data, hfAfter);
    _checkLeftovers(data);

    uint256 amount = data.pull;
    uint256 saleFee;
    if (data.sale.isSale) {
      (amount, saleFee) = _checkSale(data, actionResult);
    }

    _recordFire(data.intentHash, data.stepId, data.fireLimit);
    emit Rescued(data.intentHash, data.stepId, amount, data.hfBefore, hfAfter);

    if (!data.sale.isSale) {
      return (new address[](0), new uint256[](0), new uint256[](0), address(0));
    }
    tokens = new address[](1);
    tokens[0] = data.sale.collateral;
    fees = new uint256[](1);
    fees[0] = saleFee;
    amounts = new uint256[](1);
    recipient = data.mainAddress;
  }

  /// @inheritdoc IKSLiquidationProtectionHook
  function useCall(bytes32 callHash) external {
    require(
      msg.sender == pendingAction && pendingAction != address(0) && callHash == pendingCallHash,
      UnexpectedCall(callHash)
    );
    pendingAction = address(0);
    pendingCallHash = bytes32(0);
  }

  /// @notice Number of times a step has fired, and when it last fired
  function getStepRecord(bytes32 intentHash, uint256 stepId)
    external
    view
    returns (uint256 fireCount, uint256 lastFiredAt)
  {
    uint256 packed = stepRecord[intentHash][stepId];
    fireCount = packed & FIRE_COUNT_MASK;
    lastFiredAt = packed >> LAST_FIRED_SHIFT;
  }

  // --- before-check: pulled-token strategies (repay, supply) -------------------------------

  function _beforePull(
    bytes32 intentHash,
    IntentData calldata intentData,
    ActionData calldata actionData,
    LiquidationProtectionHookData memory hookData,
    ProtectionStep memory step,
    uint256 stepId,
    uint256 feeRate
  ) internal returns (uint256[] memory fees, bytes memory beforeExecutionData) {
    require(
      actionData.erc20Ids.length == 1 && actionData.erc20Amounts.length == 1, InvalidTokenData()
    );
    address token = _checkFundingToken(intentData, actionData, step);
    uint256 pull = actionData.erc20Amounts[0];
    _checkCapAndBudget(intentHash, intentData, actionData, step, pull);

    uint256 fee = _checkAndComputeFee(pull, feeRate, step.maxFees);
    address user = intentData.coreData.mainAddress;
    uint256 hfBefore = _checkGapAndDue(intentHash, stepId, step, hookData.venue, user);

    address action = intentData.coreData.actionContracts[actionData.actionSelectorId];
    bytes4 selector = intentData.coreData.actionSelectors[actionData.actionSelectorId];
    _checkCallData(selector, actionData.actionCalldata, token, pull - fee, user);
    _recordPendingCall(action, actionData.actionCalldata);

    fees = new uint256[](1);
    fees[0] = fee;
    BeforeData memory data;
    data.intentHash = intentHash;
    data.stepId = stepId;
    data.venue = hookData.venue;
    data.mainAddress = user;
    data.token = token;
    data.action = action;
    data.pull = pull;
    data.hfBefore = hfBefore;
    data.restoreHF = step.restoreHF;
    data.fireLimit = step.fireLimit;
    data.actionBalanceBefore = token.balanceOf(action);
    beforeExecutionData = abi.encode(data);
  }

  // --- before-check: Repay With Collateral (sale) -------------------------------------------

  function _beforeSale(
    bytes32 intentHash,
    IntentData calldata intentData,
    ActionData calldata actionData,
    LiquidationProtectionHookData memory hookData,
    ProtectionStep memory step,
    uint256 stepId,
    uint256 feeRate
  ) internal returns (uint256[] memory fees, bytes memory beforeExecutionData) {
    require(
      actionData.erc20Ids.length == 0 && actionData.erc20Amounts.length == 0, InvalidTokenData()
    );
    RepayWithCollateralParams memory p =
      abi.decode(actionData.actionCalldata, (RepayWithCollateralParams));
    address user = intentData.coreData.mainAddress;
    require(p.user == user, CallDataMismatch());
    require(hookData.maxSlippageBps <= BPS_DENOMINATOR, InvalidSlippage(hookData.maxSlippageBps));

    address aToken = IAavePool(hookData.venue).getReserveAToken(p.collateral);
    require(aToken == step.token, TokenMismatch(aToken, step.token));
    uint256 budget = _takeBudgetOf(hookData.takeBudgets, aToken);
    _checkSaleFee(p, feeRate, step.maxFees);

    uint256 hfBefore = _checkGapAndDue(intentHash, stepId, step, hookData.venue, user);
    address action = intentData.coreData.actionContracts[actionData.actionSelectorId];
    _recordPendingCall(action, actionData.actionCalldata);

    fees = new uint256[](0);
    BeforeData memory data;
    data.intentHash = intentHash;
    data.stepId = stepId;
    data.venue = hookData.venue;
    data.mainAddress = user;
    data.token = aToken;
    data.action = action;
    data.hfBefore = hfBefore;
    data.restoreHF = step.restoreHF;
    data.fireLimit = step.fireLimit;
    data.sale = _saleSnapshot(p, step, hookData, budget, aToken, msg.sender, action);
    beforeExecutionData = abi.encode(data);
  }

  function _saleSnapshot(
    RepayWithCollateralParams memory p,
    ProtectionStep memory step,
    LiquidationProtectionHookData memory hookData,
    uint256 budget,
    address aToken,
    address router,
    address action
  ) internal view returns (SaleData memory) {
    return SaleData({
      isSale: true,
      collateral: p.collateral,
      debtAsset: p.debtAsset,
      fee: p.fee,
      maxAmount: step.maxAmount,
      budget: budget,
      cumBudgetBps: step.cumBudgetBps,
      maxSlippageBps: hookData.maxSlippageBps,
      routerCollateralBefore: p.collateral.balanceOf(router),
      actionCollateralBefore: p.collateral.balanceOf(action),
      actionDebtBefore: p.debtAsset.balanceOf(action)
    });
  }

  function _takeBudgetOf(TokenBudget[] memory budgets, address aToken)
    internal
    pure
    returns (uint256)
  {
    for (uint256 i = 0; i < budgets.length; i++) {
      if (budgets[i].token == aToken) return budgets[i].amount;
    }
    revert UnknownTakeBudget(aToken);
  }

  function _checkSaleFee(RepayWithCollateralParams memory p, uint256 feeRate, uint256 maxFees)
    internal
    pure
  {
    uint256 expectedFee = _checkAndComputeFee(p.takeAmount, feeRate, maxFees);
    require(p.fee == expectedFee, FeeMismatch(p.fee, expectedFee));
  }

  // --- after-check: Repay With Collateral ---------------------------------------------------

  /// @dev checks the aTokens taken, the budget, the price, and the fee the router received. The
  ///      take, the debt repaid and the refund come from the action's return data, not from the
  ///      user's balances: the swap route runs code between the before- and after-check, and
  ///      anything it does to the user's aTokens, debt or wallet is not part of the sale. The action
  ///      is trusted for this: the router calls only ACTION_CONTRACT_ROLE holders, and the
  ///      after-check has already required that the action named by the intent called `useCall`.
  function _checkSale(BeforeData memory data, bytes calldata actionResult)
    internal
    returns (uint256 aTaken, uint256 fee)
  {
    SaleData memory s = data.sale;
    uint256 repaid;
    uint256 refunded;
    (repaid, refunded, aTaken) = abi.decode(actionResult, (uint256, uint256, uint256));

    require(s.maxAmount == 0 || aTaken <= s.maxAmount, CapExceeded(aTaken, s.maxAmount));
    uint256 spent = taken[data.intentHash][data.token];
    uint256 totalTaken = spent + aTaken;
    require(totalTaken <= s.budget, SaleTakesTooMuch(totalTaken, s.budget));
    if (s.cumBudgetBps != 0) {
      uint256 shareLimit = s.budget * s.cumBudgetBps / BPS_DENOMINATOR;
      require(totalTaken <= shareLimit, SaleShareExceeded(totalTaken, shareLimit));
    }
    taken[data.intentHash][data.token] = totalTaken;

    _checkSalePrice(data, aTaken, repaid + refunded);

    uint256 routerCollateralAfter = s.collateral.balanceOf(msg.sender);
    uint256 received = routerCollateralAfter > s.routerCollateralBefore
      ? routerCollateralAfter - s.routerCollateralBefore
      : 0;
    require(received >= s.fee, SaleFeeNotReceived(received, s.fee));
    fee = s.fee;
  }

  /// @dev what the sale gave the user, the debt repaid plus the debt token refunded, must be worth
  ///      at least the aTokens taken less the fee, less the max slippage, at the Pool oracle's prices
  function _checkSalePrice(BeforeData memory data, uint256 aTaken, uint256 proceeds) internal view {
    SaleData memory s = data.sale;
    IAavePool venue = IAavePool(data.venue);
    IAavePriceOracle oracle =
      IAavePriceOracle(IAaveAddressesProvider(venue.ADDRESSES_PROVIDER()).getPriceOracle());
    uint256 proceedsBase = _baseValue(oracle, s.debtAsset, proceeds);
    uint256 sold = aTaken > s.fee ? aTaken - s.fee : 0;
    uint256 soldBase = _baseValue(oracle, s.collateral, sold);
    uint256 floor = soldBase * (BPS_DENOMINATOR - s.maxSlippageBps) / BPS_DENOMINATOR;
    require(proceedsBase >= floor, SalePriceBelowFloor(proceedsBase, floor));
  }

  function _baseValue(IAavePriceOracle oracle, address token, uint256 units)
    internal
    view
    returns (uint256)
  {
    return units * oracle.getAssetPrice(token) / (10 ** IERC20Metadata(token).decimals());
  }

  // --- after-check: shared ------------------------------------------------------------------

  /// @dev the action's balance of the pulled token, or of the sale's collateral and debt token,
  ///      did not rise. The action itself refuses a sale that lowers them (`_settle`).
  function _checkLeftovers(BeforeData memory data) internal view {
    if (!data.sale.isSale) {
      uint256 balance = data.token.balanceOf(data.action);
      require(
        balance <= data.actionBalanceBefore, ActionKeptTokens(balance, data.actionBalanceBefore)
      );
      return;
    }
    SaleData memory s = data.sale;
    uint256 collateralLeft = s.collateral.balanceOf(data.action);
    uint256 debtLeft = s.debtAsset.balanceOf(data.action);
    require(
      collateralLeft <= s.actionCollateralBefore,
      ActionKeptTokens(collateralLeft, s.actionCollateralBefore)
    );
    require(debtLeft <= s.actionDebtBefore, ActionKeptTokens(debtLeft, s.actionDebtBefore));
  }

  function _checkCapAndBudget(
    bytes32 intentHash,
    IntentData calldata intentData,
    ActionData calldata actionData,
    ProtectionStep memory step,
    uint256 pull
  ) internal view {
    if (step.maxAmount != 0) {
      require(pull <= step.maxAmount, CapExceeded(pull, step.maxAmount));
    }
    if (step.cumBudgetBps == 0) return;

    address token = intentData.tokenData.erc20Data[actionData.erc20Ids[0]].token;
    uint256 budget = intentData.tokenData.erc20Data[actionData.erc20Ids[0]].amount;
    uint256 allowance = IKSSmartIntentRouter(msg.sender).erc20Allowances(intentHash, token);
    // the router keys the allowance by token, so a token listed twice can leave it above this entry
    require(allowance <= budget, AllowanceAboveBudget(token, allowance, budget));
    uint256 spent = budget - allowance;
    uint256 shareLimit = budget * step.cumBudgetBps / BPS_DENOMINATOR;
    require(spent + pull <= shareLimit, BudgetShareExceeded(spent + pull, shareLimit));
  }

  function _checkFundingToken(
    IntentData calldata intentData,
    ActionData calldata actionData,
    ProtectionStep memory step
  ) internal pure returns (address token) {
    uint256 tokenIndex = actionData.erc20Ids[0];
    require(tokenIndex < intentData.tokenData.erc20Data.length, InvalidTokenData());
    token = intentData.tokenData.erc20Data[tokenIndex].token;
    require(token == step.token, TokenMismatch(token, step.token));
  }

  function _checkAndComputeFee(uint256 pull, uint256 feeRate, uint256 maxFees)
    internal
    pure
    returns (uint256)
  {
    uint256 maxFeeRate = maxFees >> FEE_CAP_SHIFT;
    require(
      feeRate <= maxFeeRate && feeRate <= FEE_DENOMINATOR, FeeRateTooHigh(feeRate, maxFeeRate)
    );
    return pull * feeRate / FEE_DENOMINATOR;
  }

  /// @dev the min gap, then the HF band and the time window; returns the HF read
  function _checkGapAndDue(
    bytes32 intentHash,
    uint256 stepId,
    ProtectionStep memory step,
    address venue,
    address user
  ) internal view returns (uint256 hfBefore) {
    uint256 packed = stepRecord[intentHash][stepId];
    if (packed & FIRE_COUNT_MASK != 0) {
      uint256 lastFiredAt = packed >> LAST_FIRED_SHIFT;
      require(
        block.timestamp >= lastFiredAt + step.minGap, MinGapNotElapsed(lastFiredAt, step.minGap)
      );
    }
    hfBefore = _readHealthFactor(venue, user);
    require(
      LiquidationProtectionConditions.isDue(step.conditions, hfBefore, block.timestamp),
      StepNotDue(stepId)
    );
  }

  function _decodeRequest(IntentData calldata intentData, ActionData calldata actionData)
    internal
    view
    returns (LiquidationProtectionHookData memory hookData, uint256 stepId, uint256 feeRate)
  {
    hookData = abi.decode(intentData.coreData.hookIntentData, (LiquidationProtectionHookData));
    require(hookData.venue == POOL, UnknownPool(hookData.venue));
    require(hookData.marketId == bytes32(0), UnknownMarket(hookData.marketId));
    (stepId, feeRate) = abi.decode(actionData.hookActionData, (uint256, uint256));
    require(stepId < hookData.steps.length, InvalidStepId(stepId));
  }

  function _checkCallData(
    bytes4 selector,
    bytes calldata callData,
    address token,
    uint256 netAmount,
    address mainAddress
  ) internal pure {
    if (selector == IKSLiquidationProtectionAction.repay.selector) {
      (address asset, uint256 amount,, address user) =
        abi.decode(callData, (address, uint256, uint256, address));
      require(asset == token && amount == netAmount && user == mainAddress, CallDataMismatch());
    } else if (selector == IKSLiquidationProtectionAction.supply.selector) {
      (address asset, uint256 amount, address user) =
        abi.decode(callData, (address, uint256, address));
      require(asset == token && amount == netAmount && user == mainAddress, CallDataMismatch());
    } else {
      revert UnsupportedSelector(selector);
    }
  }

  function _recordPendingCall(address action, bytes calldata callData) internal {
    require(pendingAction == address(0), CallInFlight());
    pendingAction = action;
    pendingCallHash = keccak256(callData);
  }

  function _checkRestored(BeforeData memory data, uint256 hfAfter) internal view {
    require(hfAfter > data.hfBefore, HFNotRaised(data.hfBefore, hfAfter));
    uint256 limit = data.restoreHF > type(uint256).max - RESTORE_TOLERANCE
      ? type(uint256).max
      : data.restoreHF + RESTORE_TOLERANCE;
    require(hfAfter <= limit, HFAboveRestoreLimit(hfAfter, limit));
  }

  function _recordFire(bytes32 intentHash, uint256 stepId, uint8 fireLimit) internal {
    uint256 packed = stepRecord[intentHash][stepId];
    uint256 fireCount = packed & FIRE_COUNT_MASK;
    require(fireLimit == 0 || fireCount < fireLimit, FireLimitReached(fireCount));
    if (fireCount < FIRE_COUNT_MASK) fireCount++;
    stepRecord[intentHash][stepId] = fireCount | (block.timestamp << LAST_FIRED_SHIFT);
  }

  function _readHealthFactor(address venue, address user) internal view returns (uint256 hf) {
    (,,,,, hf) = IAavePool(venue).getUserAccountData(user);
  }
}
