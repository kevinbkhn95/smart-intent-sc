// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.0;

import {KSSmartIntentHasher} from 'src/KSSmartIntentHasher.sol';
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
import {TokenBudget} from 'src/hooks/liquidation-protection/LiquidationProtectionTypes.sol';
import {IKSSmartIntentRouter} from 'src/interfaces/IKSSmartIntentRouter.sol';
import {IAavePool} from 'src/interfaces/aave/IAavePool.sol';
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
import {KSRoles} from 'ks-common-sc/src/libraries/KSRoles.sol';

import {Test} from 'forge-std/Test.sol';
import {IAccessControl} from 'openzeppelin-contracts/contracts/access/IAccessControl.sol';
import {IERC20} from 'openzeppelin-contracts/contracts/token/ERC20/IERC20.sol';

interface IRouterAdmin is IAccessControl {
  function defaultAdmin() external view returns (address);
  function updateForwarder(address newForwarder) external;
}

interface IPoolWithBorrow is IAavePool {
  function borrow(
    address asset,
    uint256 amount,
    uint256 interestRateMode,
    uint16 ref,
    address onBehalfOf
  ) external;
}

interface IPriceOracle {
  function getAssetPrice(address asset) external view returns (uint256);
  function getPriceOracle() external view returns (address);
}

interface IPoolAddressesProvider {
  function getPriceOracle() external view returns (address);
}

/// @notice Base fork setup: the live Smart Intent router, deployed hook and action, a real Aave v3
/// position, and signatures from test keys (TDD 4.2)
abstract contract BaseForkBase is Test {
  uint256 internal constant FORK_BLOCK = 65_521_869;
  uint256 internal constant TOLERANCE = 0.01e18;
  uint256 internal constant RESTORE_HF = 1.5e18;
  uint256 internal constant FEE_RATE = 500;
  uint8 internal constant REPAY_ID = 0;
  uint8 internal constant SUPPLY_ID = 1;
  uint32 internal constant MIN_GAP = 10;
  bytes32 internal constant ACTION_CONTRACT_ROLE = keccak256('ACTION_CONTRACT_ROLE');

  address internal constant ROUTER = 0xaEE04d31696D14bCe773Db6d1aCEc3398ee09974;
  address internal constant FORWARDER = 0xdfc2c23366897a83b5982E67Adda04EB9f481Ad1;
  address internal constant POOL = 0xA238Dd80C259a72e81d7e4664a9801593F98d1c5;
  address internal constant WETH = 0x4200000000000000000000000000000000000006;
  address internal constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
  address internal constant ADDRESSES_PROVIDER = 0xe20fCBdBfFC4Dd138cE8b2E6FBb6CB49777ad64D;
  address internal constant FLASH_ADAPTER = 0xD81E384641c84B85A723e360aA0876a486D10C2f;
  address internal constant MORPHO = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;
  address internal constant SWAP_ROUTER = 0x6131B5fae19EA4f9D964eAc0408E4408b66337b5;

  address internal protocolRecipient = makeAddr('protocolRecipient');
  address internal alice;
  uint256 internal aliceKey;
  address internal operator;
  uint256 internal operatorKey;
  address internal guardian;
  uint256 internal guardianKey;
  address internal oracle;
  address internal admin;

  KSLiquidationProtectionHook internal hook;
  KSLiquidationProtectionAction internal action;
  /// @dev the action the sale strategy names; a test may point it at another deployment
  address internal saleAction;
  KSSmartIntentHasher internal hasher;

  function setUp() public virtual {
    vm.createSelectFork('base_mainnet', FORK_BLOCK);
    (alice, aliceKey) = makeAddrAndKey('alice');
    (operator, operatorKey) = makeAddrAndKey('operator');
    (guardian, guardianKey) = makeAddrAndKey('guardian');
    // The test-key addresses are public: on Base some carry an EIP-7702 delegation, which makes the
    // router treat them as contracts. Clear the code so they verify as plain EOAs.
    vm.etch(alice, '');
    vm.etch(operator, '');
    vm.etch(guardian, '');
    oracle = IPoolAddressesProvider(ADDRESSES_PROVIDER).getPriceOracle();
    admin = IRouterAdmin(ROUTER).defaultAdmin();
    hasher = new KSSmartIntentHasher();

    address[] memory routers = new address[](1);
    routers[0] = ROUTER;
    hook = new KSLiquidationProtectionHook(routers, POOL, TOLERANCE);
    action = new KSLiquidationProtectionAction(
      POOL, address(hook), ROUTER, FLASH_ADAPTER, MORPHO, SWAP_ROUTER
    );

    saleAction = address(action);
    vm.startPrank(admin);
    IRouterAdmin(ROUTER).grantRole(ACTION_CONTRACT_ROLE, address(action));
    IRouterAdmin(ROUTER).grantRole(KSRoles.GUARDIAN_ROLE, guardian);
    vm.stopPrank();
  }

  // --- position ---------------------------------------------------------------------------

  /// @dev supplies WETH and borrows USDC so that HF is about 2 at the fork's prices
  function _openPosition(uint256 wethAmount) internal {
    deal(WETH, alice, wethAmount);
    vm.startPrank(alice);
    IERC20(WETH).approve(POOL, type(uint256).max);
    IAavePool(POOL).supply(WETH, wethAmount, alice, 0);
    (uint256 collBase,,, uint256 lt,,) = IAavePool(POOL).getUserAccountData(alice);
    uint256 debtBase = collBase * lt / 1e4 / 2;
    uint256 usdcAmount = debtBase * 1e6 / IPriceOracle(oracle).getAssetPrice(USDC);
    IPoolWithBorrow(POOL).borrow(USDC, usdcAmount, 2, 0, alice);
    vm.stopPrank();
  }

  /// @dev moves the WETH oracle price so the position's HF becomes `targetHF` (1e18 scaled)
  function _moveHealthFactorTo(uint256 targetHF) internal {
    (uint256 collBase, uint256 debtBase,, uint256 lt,,) = IAavePool(POOL).getUserAccountData(alice);
    uint256 currentPrice = IPriceOracle(oracle).getAssetPrice(WETH);
    uint256 newPrice = targetHF * debtBase * 1e4 * currentPrice / (1e18 * lt * collBase);
    _setWethPrice(newPrice);
  }

  function _setWethPrice(uint256 price) internal {
    vm.mockCall(
      oracle, abi.encodeWithSelector(IPriceOracle.getAssetPrice.selector, WETH), abi.encode(price)
    );
  }

  /// @dev USDC repay, net of the 0.1% buffer and the fee, that brings HF to `restoreHF`
  function _repayNet(uint256 restoreHF) internal view returns (uint256) {
    (uint256 collBase, uint256 debtBase,, uint256 lt,,) = IAavePool(POOL).getUserAccountData(alice);
    uint256 targetDebtBase = (collBase * lt / 1e4) * 1e18 / restoreHF;
    uint256 repayBase = debtBase - targetDebtBase;
    uint256 usdcPrice = IPriceOracle(oracle).getAssetPrice(USDC);
    return repayBase * 1e6 / usdcPrice * 1001 / 1000 + 1;
  }

  // --- intents ----------------------------------------------------------------------------

  function _step(uint8 selectorId, address token, uint256 hfMax, uint8 fireLimit)
    internal
    view
    returns (ProtectionStep memory step)
  {
    step.conditions = _band(0, hfMax, block.timestamp + 30 days);
    step.actionSelectorId = selectorId;
    step.token = token;
    step.restoreHF = RESTORE_HF;
    step.minGap = MIN_GAP;
    step.fireLimit = fireLimit;
    step.maxFees = uint256(FEE_RATE) << 128;
  }

  function _band(uint256 minHF, uint256 maxHF, uint256 endTime)
    internal
    pure
    returns (Node[] memory nodes)
  {
    nodes = new Node[](3);
    uint256[] memory children = new uint256[](2);
    children[0] = 1;
    children[1] = 2;
    nodes[0] = Node({
      operationType: OperationType.AND,
      condition: Condition({conditionType: ConditionType.wrap(0), data: ''}),
      childrenIndexes: children
    });
    nodes[1] = Node({
      operationType: OperationType.AND,
      condition: Condition({
        conditionType: ConditionType.wrap(keccak256('HEALTH_FACTOR_BASED')),
        data: abi.encode(minHF, maxHF)
      }),
      childrenIndexes: new uint256[](0)
    });
    nodes[2] = Node({
      operationType: OperationType.AND,
      condition: Condition({
        conditionType: ConditionType.wrap(keccak256('TIME_BASED')),
        data: abi.encode(uint256(0), endTime)
      }),
      childrenIndexes: new uint256[](0)
    });
  }

  function _intent(ProtectionStep memory step, address budgetToken, uint256 budget)
    internal
    view
    returns (IntentData memory)
  {
    return _intentWith(step, budgetToken, budget, new TokenBudget[](0), 0);
  }

  /// @dev the intent for the three strategies; `budgetToken` zero means no wallet pull (sale)
  function _intentWith(
    ProtectionStep memory step,
    address budgetToken,
    uint256 budget,
    TokenBudget[] memory takeBudgets,
    uint256 slippageBps
  ) internal view returns (IntentData memory data) {
    ProtectionStep[] memory steps = new ProtectionStep[](1);
    steps[0] = step;
    bytes4[] memory selectors = new bytes4[](3);
    selectors[0] = IKSLiquidationProtectionAction.repay.selector;
    selectors[1] = IKSLiquidationProtectionAction.supply.selector;
    selectors[2] = IKSLiquidationProtectionAction.repayWithCollateral.selector;
    address[] memory actions = new address[](3);
    actions[0] = address(action);
    actions[1] = address(action);
    actions[2] = saleAction;

    LiquidationProtectionHookData memory hookData = LiquidationProtectionHookData({
      venue: POOL,
      marketId: bytes32(0),
      maxSlippageBps: slippageBps,
      takeBudgets: takeBudgets,
      steps: steps
    });
    ERC20Data[] memory erc20Data =
      budgetToken == address(0) ? new ERC20Data[](0) : new ERC20Data[](1);
    if (budgetToken != address(0)) {
      erc20Data[0] = ERC20Data({token: budgetToken, amount: budget, permitData: ''});
    }

    data.coreData = IntentCoreData({
      mainAddress: alice,
      signatureVerifier: address(0),
      delegatedKey: abi.encode(operator),
      actionContracts: actions,
      actionSelectors: selectors,
      hook: address(hook),
      hookIntentData: abi.encode(hookData)
    });
    data.tokenData = TokenData({erc20Data: erc20Data, erc721Data: new ERC721Data[](0)});
    data.extraData = abi.encode(keccak256(abi.encode(block.timestamp, budget, step.token)));
  }

  function _intentHash(IntentData memory data) internal view returns (bytes32) {
    return keccak256(
      abi.encodePacked(
        '\x19\x01', IKSSmartIntentRouter(ROUTER).DOMAIN_SEPARATOR(), hasher.hashIntentData(data)
      )
    );
  }

  function _witnessHash(bytes32 intentHash, ActionData memory data)
    internal
    view
    returns (bytes32)
  {
    return keccak256(
      abi.encodePacked(
        '\x19\x01',
        IKSSmartIntentRouter(ROUTER).DOMAIN_SEPARATOR(),
        hasher.hashActionWitness(intentHash, data)
      )
    );
  }

  function _sign(uint256 key, bytes32 digest) internal pure returns (bytes memory) {
    (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
    return abi.encodePacked(r, s, v);
  }

  /// @dev repay action with `pull` USDC from the wallet; the router sends pull minus fee to the action
  function _repayAction(uint256 pull, uint256 nonce, uint256 stepId)
    internal
    view
    returns (ActionData memory data)
  {
    uint256 fee = pull * FEE_RATE / 1e6;
    return _action(
      REPAY_ID, abi.encode(USDC, pull - fee, uint256(2), alice), pull, nonce, stepId, FEE_RATE
    );
  }

  function _supplyAction(uint256 pull, uint256 nonce, uint256 stepId)
    internal
    view
    returns (ActionData memory data)
  {
    uint256 fee = pull * FEE_RATE / 1e6;
    return _action(SUPPLY_ID, abi.encode(WETH, pull - fee, alice), pull, nonce, stepId, FEE_RATE);
  }

  function _action(
    uint8 selectorId,
    bytes memory callData,
    uint256 pull,
    uint256 nonce,
    uint256 stepId,
    uint256 feeRate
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
    data.deadline = block.timestamp + 60;
    data.nonce = nonce;
  }

  /// @dev the user's signature on the intent, which the first rescue carries
  function _userSig(IntentData memory data) internal view returns (bytes memory) {
    return _sign(aliceKey, _intentHash(data));
  }

  /// @dev the operator's and guardian's signatures on the action
  function _actionSigs(IntentData memory intentData, ActionData memory actionData)
    internal
    view
    returns (bytes memory dkSig, bytes memory gdSig)
  {
    bytes32 witness = _witnessHash(_intentHash(intentData), actionData);
    dkSig = _sign(operatorKey, witness);
    gdSig = _sign(guardianKey, witness);
  }

  /// @dev first rescue: the router verifies the user's signature and delegates the intent
  function _executeFirst(IntentData memory intentData, ActionData memory actionData) internal {
    (bytes memory dkSig, bytes memory gdSig) = _actionSigs(intentData, actionData);
    IKSSmartIntentRouter(ROUTER)
      .executeWithSignedIntent(intentData, _userSig(intentData), dkSig, guardian, gdSig, actionData);
  }

  /// @dev later rescues: the intent is already delegated, so `execute` takes only the action
  function _execute(IntentData memory intentData, ActionData memory actionData) internal {
    (bytes memory dkSig, bytes memory gdSig) = _actionSigs(intentData, actionData);
    IKSSmartIntentRouter(ROUTER).execute(intentData, dkSig, guardian, gdSig, actionData);
  }

  /// @dev signatures for `execute`, computed before a cheatcode expectation is set
  function _executeArgs(IntentData memory intentData, ActionData memory actionData)
    internal
    view
    returns (bytes memory dkSig, bytes memory gdSig)
  {
    return _actionSigs(intentData, actionData);
  }

  function _fundUser(address token, uint256 amount) internal {
    deal(token, alice, amount);
    vm.prank(alice);
    IERC20(token).approve(ROUTER, type(uint256).max);
  }
}
