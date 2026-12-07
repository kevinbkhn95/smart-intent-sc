// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.0;

import {MockAavePool} from './mocks/MockAavePool.sol';
import {MockFlashAdapter} from './mocks/MockFlashAdapter.sol';
import {MockRouter} from './mocks/MockRouter.sol';
import {MockSwapRouter} from './mocks/MockSwapRouter.sol';
import {MockUSDC} from './mocks/MockUSDC.sol';

import {KSLiquidationProtectionAction} from 'src/actions/KSLiquidationProtectionAction.sol';
import {
  KSLiquidationProtectionHook
} from 'src/hooks/liquidation-protection/KSLiquidationProtectionHook.sol';
import {
  LiquidationProtectionConditions
} from 'src/hooks/liquidation-protection/LiquidationProtectionConditions.sol';
import {
  LiquidationProtectionHookData,
  ProtectionStep,
  TokenBudget
} from 'src/hooks/liquidation-protection/LiquidationProtectionTypes.sol';
import {
  IKSLiquidationProtectionAction
} from 'src/interfaces/actions/IKSLiquidationProtectionAction.sol';
import {ActionData} from 'src/types/ActionData.sol';
import {Condition, ConditionType, Node, OperationType} from 'src/types/ConditionTree.sol';
import {ERC20Data} from 'src/types/ERC20Data.sol';
import {ERC721Data} from 'src/types/ERC721Data.sol';
import {FeeConfig, FeeInfo} from 'src/types/FeeInfo.sol';
import {IntentCoreData} from 'src/types/IntentCoreData.sol';
import {IntentData} from 'src/types/IntentData.sol';
import {TokenData} from 'src/types/TokenData.sol';

import {KSGenericForwarder} from 'ks-common-sc/src/KSGenericForwarder.sol';

import {Test} from 'forge-std/Test.sol';
import {ERC20Mock} from 'openzeppelin-contracts/contracts/mocks/token/ERC20Mock.sol';
import {IERC20} from 'openzeppelin-contracts/contracts/token/ERC20/IERC20.sol';

/// @notice Shared builders for the Liquidation Protection unit tests (mocked Pool, real action)
abstract contract LiquidationProtectionBase is Test {
  uint256 internal constant TOLERANCE = 0.01e18;
  uint256 internal constant BUDGET = 1000e6;
  uint256 internal constant RESTORE_HF = 1.5e18;
  uint256 internal constant HF_BAND_MAX = 1.3e18;
  uint256 internal constant FEE_RATE = 500; // 5 bps, 1e6 = 100%
  uint256 internal constant MAX_FEE_RATE = 1000;
  uint8 internal constant REPAY_SELECTOR_ID = 0;
  uint8 internal constant SUPPLY_SELECTOR_ID = 1;
  uint32 internal constant MIN_GAP = 10;
  uint256 internal constant START_TIME = 1_800_000_000;
  bytes32 internal constant INTENT_HASH = keccak256('intent');

  address internal user = makeAddr('user');
  address internal operator = makeAddr('operator');
  address internal protocolRecipient = makeAddr('protocolRecipient');

  MockUSDC internal usdc;
  /// @dev the second reserve; sale tests use it as collateral (its aToken is `aOther`)
  ERC20Mock internal otherToken;
  address internal aUsdc;
  address internal aOther;
  MockAavePool internal pool;
  MockFlashAdapter internal flashAdapter;
  MockSwapRouter internal swapRouter;
  MockRouter internal router;
  KSGenericForwarder internal forwarder;
  KSLiquidationProtectionHook internal hook;
  KSLiquidationProtectionAction internal action;

  function setUp() public virtual {
    vm.warp(START_TIME);
    usdc = new MockUSDC();
    otherToken = new ERC20Mock();
    pool = new MockAavePool(address(usdc));
    aUsdc = pool.getReserveAToken(address(usdc));
    aOther = pool.addReserve(address(otherToken));
    forwarder = new KSGenericForwarder();
    router = new MockRouter(address(forwarder));
    flashAdapter = new MockFlashAdapter();
    swapRouter = new MockSwapRouter();

    address[] memory routers = new address[](1);
    routers[0] = address(router);
    hook = new KSLiquidationProtectionHook(routers, address(pool), TOLERANCE);
    action = new KSLiquidationProtectionAction(
      address(pool),
      address(hook),
      address(router),
      address(flashAdapter),
      makeAddr('morpho'),
      address(swapRouter)
    );

    usdc.mint(user, 10 * BUDGET);
    usdc.mint(address(swapRouter), 1e12);
    vm.startPrank(user);
    usdc.approve(address(router), type(uint256).max);
    IERC20(aUsdc).approve(address(action), type(uint256).max);
    IERC20(aOther).approve(address(action), type(uint256).max);
    vm.stopPrank();
    router.setAllowance(INTENT_HASH, address(usdc), BUDGET);
  }

  /// @dev a step over the band [0, HF_BAND_MAX) with a restore-to of 1.5, repaying from USDC
  function _repayStep() internal view returns (ProtectionStep memory) {
    return _step(REPAY_SELECTOR_ID, 0, HF_BAND_MAX, 0, START_TIME + 30 days);
  }

  function _supplyStep() internal view returns (ProtectionStep memory) {
    return _step(SUPPLY_SELECTOR_ID, 0, HF_BAND_MAX, 0, START_TIME + 30 days);
  }

  function _step(uint8 selectorId, uint256 minHF, uint256 maxHF, uint256 start, uint256 end)
    internal
    view
    returns (ProtectionStep memory step)
  {
    step.conditions = _band(minHF, maxHF, start, end);
    step.actionSelectorId = selectorId;
    step.token = address(usdc);
    step.restoreHF = RESTORE_HF;
    step.minGap = MIN_GAP;
    step.maxFees = uint256(MAX_FEE_RATE) << 128;
  }

  /// @dev node 0: AND(node 1 HF leaf, node 2 TIME leaf)
  function _band(uint256 minHF, uint256 maxHF, uint256 start, uint256 end)
    internal
    pure
    returns (Node[] memory nodes)
  {
    nodes = new Node[](3);
    uint256[] memory children = new uint256[](2);
    children[0] = 1;
    children[1] = 2;
    nodes[0] = _node(
      OperationType.AND, Condition({conditionType: ConditionType.wrap(0), data: ''}), children
    );
    nodes[1] = _node(OperationType.AND, _hfCondition(minHF, maxHF), new uint256[](0));
    nodes[2] = _node(
      OperationType.AND,
      Condition({
        conditionType: ConditionType.wrap(keccak256('TIME_BASED')), data: abi.encode(start, end)
      }),
      new uint256[](0)
    );
  }

  function _node(OperationType op, Condition memory condition, uint256[] memory children)
    internal
    pure
    returns (Node memory)
  {
    return Node({operationType: op, condition: condition, childrenIndexes: children});
  }

  function _hfCondition(uint256 minHF, uint256 maxHF) internal pure returns (Condition memory) {
    return Condition({
      conditionType: ConditionType.wrap(keccak256('HEALTH_FACTOR_BASED')),
      data: abi.encode(minHF, maxHF)
    });
  }

  function _intent(ProtectionStep[] memory steps) internal view returns (IntentData memory) {
    return _intentWithSelectors(steps, _repayAndSupplySelectors(), address(usdc));
  }

  function _intentWithSelectors(
    ProtectionStep[] memory steps,
    bytes4[] memory selectors,
    address budgetToken
  ) internal view returns (IntentData memory data) {
    LiquidationProtectionHookData memory hookData =
      LiquidationProtectionHookData({
        venue: address(pool),
        marketId: bytes32(0),
        maxSlippageBps: 0,
        takeBudgets: new TokenBudget[](0),
        steps: steps
      });

    address[] memory actions = new address[](selectors.length);
    for (uint256 i = 0; i < selectors.length; i++) {
      actions[i] = address(action);
    }

    ERC20Data[] memory erc20Data = new ERC20Data[](1);
    erc20Data[0] = ERC20Data({token: budgetToken, amount: BUDGET, permitData: ''});

    data.coreData = IntentCoreData({
      mainAddress: user,
      signatureVerifier: address(0),
      delegatedKey: abi.encode(operator),
      actionContracts: actions,
      actionSelectors: selectors,
      hook: address(hook),
      hookIntentData: abi.encode(hookData)
    });
    data.tokenData = TokenData({erc20Data: erc20Data, erc721Data: new ERC721Data[](0)});
    data.extraData = abi.encode(keccak256('salt'));
  }

  function _repayAndSupplySelectors() internal pure returns (bytes4[] memory selectors) {
    selectors = new bytes4[](2);
    selectors[0] = IKSLiquidationProtectionAction.repay.selector;
    selectors[1] = IKSLiquidationProtectionAction.supply.selector;
  }

  /// @dev a repay of `pull` USDC; the router sends the action pull minus the fee at `feeRate`
  function _repayAction(uint256 pull, uint256 feeRate, uint256 stepId)
    internal
    view
    returns (ActionData memory data)
  {
    uint256 net = pull - _feeOf(pull, feeRate);
    return _action(
      REPAY_SELECTOR_ID, abi.encode(address(usdc), net, uint256(2), user), pull, feeRate, stepId
    );
  }

  function _supplyAction(uint256 pull, uint256 feeRate, uint256 stepId)
    internal
    view
    returns (ActionData memory data)
  {
    uint256 net = pull - _feeOf(pull, feeRate);
    return _action(SUPPLY_SELECTOR_ID, abi.encode(address(usdc), net, user), pull, feeRate, stepId);
  }

  function _feeOf(uint256 pull, uint256 feeRate) internal pure returns (uint256) {
    return pull * feeRate / 1e6;
  }

  function _action(
    uint8 selectorId,
    bytes memory callData,
    uint256 pull,
    uint256 feeRate,
    uint256 stepId
  ) internal view returns (ActionData memory data) {
    uint256[] memory ids = new uint256[](1);
    uint256[] memory amounts = new uint256[](1);
    amounts[0] = pull;
    FeeConfig[][] memory partnerConfigs = new FeeConfig[][](1);
    partnerConfigs[0] = new FeeConfig[](0);

    data.erc20Ids = ids;
    data.erc20Amounts = amounts;
    data.erc721Ids = new uint256[](0);
    data.feeInfo =
      FeeInfo({protocolRecipient: protocolRecipient, partnerFeeConfigs: partnerConfigs});
    data.approvalFlags = 1;
    data.actionSelectorId = selectorId;
    data.actionCalldata = callData;
    data.hookActionData = abi.encode(stepId, feeRate);
    data.extraData = '';
    data.deadline = START_TIME + 60;
    data.nonce = 1;
  }

  function _runRescue(IntentData memory intentData, ActionData memory actionData) internal {
    router.execute(hook, INTENT_HASH, intentData, actionData);
  }

  /// @dev a pool with a leveraged position: collateral 1500, debt 1000 (HF 1.2 at 80% LT)
  function _setLeveragedPosition() internal {
    pool.setCollateral(user, 1500e6);
    pool.setDebt(user, 1000e6);
  }
}
