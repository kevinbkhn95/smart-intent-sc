// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {LiquidationProtectionBase} from './LiquidationProtectionBase.t.sol';
import {MockAToken} from './mocks/MockAToken.sol';
import {MockAavePool} from './mocks/MockAavePool.sol';
import {MockSwapRouter} from './mocks/MockSwapRouter.sol';
import {MockLiquidator, MockOrderBook} from './mocks/MockSwapSideEffects.sol';

import {KSLiquidationProtectionAction} from 'src/actions/KSLiquidationProtectionAction.sol';

import {
  KSLiquidationProtectionHook
} from 'src/hooks/liquidation-protection/KSLiquidationProtectionHook.sol';
import {
  LiquidationProtectionHookData,
  ProtectionStep,
  TokenBudget
} from 'src/hooks/liquidation-protection/LiquidationProtectionTypes.sol';
import {
  IKSLiquidationProtectionAction,
  RepayWithCollateralParams
} from 'src/interfaces/actions/IKSLiquidationProtectionAction.sol';
import {ActionData} from 'src/types/ActionData.sol';
import {IntentData} from 'src/types/IntentData.sol';

import {CustomRevert} from 'ks-common-sc/src/libraries/CustomRevert.sol';

import {IERC20Errors} from 'openzeppelin-contracts/contracts/interfaces/draft-IERC6093.sol';
import {ERC20Mock} from 'openzeppelin-contracts/contracts/mocks/token/ERC20Mock.sol';
import {IERC20} from 'openzeppelin-contracts/contracts/token/ERC20/IERC20.sol';

/// @notice Unit tests of Repay With Collateral: the sale's checks, each failing alone, and the
/// flash-loan paths, on the mocked Pool (WETH-like collateral `otherToken` against USDC debt)
contract KSLiquidationProtectionSaleTest is LiquidationProtectionBase {
  uint8 internal constant SALE_SELECTOR_ID = 2;
  uint8 internal constant SOURCE_MORPHO = 0;
  uint8 internal constant SOURCE_AAVE = 1;
  uint256 internal constant WETH_PRICE = 2000e8;
  uint256 internal constant TAKE = 0.5e18;
  uint256 internal constant FULL_BUDGET = 10e18;
  /// @dev covers Aave's 5 bps flash-loan premium, which the sale pays (design: maxSlippageBps)
  uint256 internal constant AAVE_SLIPPAGE_BPS = 10;
  address internal sink = makeAddr('sink');

  function setUp() public override {
    super.setUp();
    pool.setPrice(address(otherToken), WETH_PRICE);
    pool.setCollateralOf(address(otherToken), user, 4e18);
    pool.setDebt(user, 5000e6);
    swapRouter.setRate(2000e6);
  }

  // --- happy paths --------------------------------------------------------------------------

  function test_saleRepaysDebtTakesCollateralAndRestoresHealthFactor() public {
    _runRescue(_saleIntent(_saleStep(aOther, 0, 0), _budgets(FULL_BUDGET), 0), _sale(TAKE, 0, 0));

    assertEq(pool.debtOf(user), 4000e6, 'debt repaid by the swap output');
    assertEq(IERC20(aOther).balanceOf(user), 3.5e18, 'aTokens taken');
    assertEq(hook.taken(INTENT_HASH, aOther), TAKE, 'taken recorded');
    (uint256 fireCount,) = hook.getStepRecord(INTENT_HASH, 0);
    assertEq(fireCount, 1, 'fire recorded');
  }

  function test_saleWithAaveLenderSucceedsWhenLoanAndWithdrawFit() public {
    // Arrange: the Pool holds 4 WETH; the loan (sized so the take covers its 5 bps premium) and
    // the 0.5 withdraw both fit
    uint256 poolBefore = otherToken.balanceOf(address(pool));
    RepayWithCollateralParams memory p =
      _saleParams(address(otherToken), address(usdc), TAKE, 0, SOURCE_AAVE);

    _runRescue(
      _saleIntent(_saleStep(aOther, 0, 0), _budgets(FULL_BUDGET), AAVE_SLIPPAGE_BPS),
      _saleWith(p, 0)
    );

    uint256 premium = p.flashAmount * 5 / 1e4;
    assertEq(pool.debtOf(user), 5000e6 - p.flashAmount * 2000e6 / 1e18, 'debt repaid by the sale');
    assertEq(
      otherToken.balanceOf(address(pool)), poolBefore - TAKE + premium, 'Aave got its premium back'
    );
    assertEq(otherToken.balanceOf(address(flashAdapter)), 0, 'adapter passed the loan on');
    assertEq(
      otherToken.balanceOf(user), TAKE - p.flashAmount - premium, 'take surplus refunded to user'
    );
  }

  function test_aaveLenderRevertsWhenTheTakeDoesNotCoverThePremium() public {
    // Arrange: the loan equals the take, so nothing is left for Aave's premium
    RepayWithCollateralParams memory p =
      _saleParams(address(otherToken), address(usdc), TAKE, 0, SOURCE_MORPHO);
    p.source = SOURCE_AAVE;
    IntentData memory intentData =
      _saleIntent(_saleStep(aOther, 0, 0), _budgets(FULL_BUDGET), AAVE_SLIPPAGE_BPS);

    vm.expectRevert(_transferShort(address(otherToken), TAKE, TAKE + TAKE * 5 / 1e4));
    _runRescue(intentData, _saleWith(p, 0));
  }

  function test_aaveLenderRevertsWhenLoanPlusWithdrawExceedsLiquidity() public {
    // Arrange: the 3.5 loan fits in the Pool's 4 WETH, the 3.5 withdraw does not after it
    ActionData memory actionData = _sale(3.5e18, 0, SOURCE_AAVE);
    IntentData memory intentData = _saleIntent(_saleStep(aOther, 0, 0), _budgets(FULL_BUDGET), 0);

    uint256 flash = 3.5e18 * 1e4 / (1e4 + flashAdapter.aavePremiumBps());

    vm.expectRevert(
      abi.encodeWithSelector(
        MockAavePool.NotEnoughLiquidity.selector, address(otherToken), 3.5e18, 4e18 - flash
      )
    );
    _runRescue(intentData, actionData);
  }

  function test_saleOfCollateralEqualToDebtAssetUsesNoSwap() public {
    // Arrange: USDC collateral against USDC debt; the flash loan is repaid with the debt
    pool.setCollateralOf(address(otherToken), user, 0);
    pool.setCollateral(user, 1500e6);
    pool.setDebt(user, 1000e6);
    IntentData memory intentData =
      _saleIntent(_saleStep(aUsdc, 0, 0), _budgetsFor(aUsdc, 1000e6), 0);

    _runRescue(intentData, _saleFor(address(usdc), address(usdc), 200e6, 0, SOURCE_MORPHO));

    assertEq(pool.debtOf(user), 800e6, 'debt repaid without a swap');
    assertEq(IERC20(aUsdc).balanceOf(user), 1300e6, 'USDC aTokens taken');
  }

  function test_saleAboveReserveDebtRefundsTheRest() public {
    // Arrange: USDC debt 1000 is smaller than the 1200 the sale brings in; a WETH debt stays
    pool.setDebt(user, 1000e6);
    pool.setDebtOf(address(otherToken), user, 2e18);
    swapRouter.setRate(2400e6);
    uint256 usdcBefore = usdc.balanceOf(user);

    _runRescue(_saleIntent(_saleStep(aOther, 0, 0), _budgets(FULL_BUDGET), 0), _sale(TAKE, 0, 0));

    assertEq(pool.debtOf(user), 0, 'USDC debt repaid in full');
    assertEq(usdc.balanceOf(user) - usdcBefore, 200e6, 'surplus USDC refunded to the user');
  }

  function test_saleRepaysOnlyTheChosenReserveAndKeepsHealthFactorAboveOne() public {
    // Arrange: USDC 1000 and 2 WETH of debt; the sale repays the USDC reserve only
    pool.setDebt(user, 1000e6);
    pool.setDebtOf(address(otherToken), user, 2e18);

    _runRescue(_saleIntent(_saleStep(aOther, 0, 0), _budgets(FULL_BUDGET), 0), _sale(TAKE, 0, 0));

    assertEq(pool.debtOf(user), 0, 'chosen reserve repaid');
    assertEq(pool.debtOfAsset(address(otherToken), user), 2e18, 'other reserve untouched');
    (,,,,, uint256 hf) = pool.getUserAccountData(user);
    assertGe(hf, 1e18, 'health factor stays at or above one');
  }

  function test_actionRefundsATokenDustLeftByWithdrawToTheUser() public {
    // Arrange: the Pool's withdraw leaves 2 wei of aToken with the action
    pool.setWithdrawDust(2);

    _runRescue(_saleIntent(_saleStep(aOther, 0, 0), _budgets(FULL_BUDGET), 0), _sale(TAKE, 0, 0));

    assertEq(IERC20(aOther).balanceOf(address(action)), 0, 'no aToken kept by the action');
    assertEq(IERC20(aOther).balanceOf(user), 3.5e18 + 2, 'dust refunded to the user');
    assertEq(hook.taken(INTENT_HASH, aOther), TAKE - 2, 'taken measured from the user');
  }

  function test_withdrawDustMakesTheMeasuredTakeTwoWeiSmaller() public {
    // Arrange: the Pool leaves 2 wei of aToken, so the measured take is 2 wei under the take
    pool.setWithdrawDust(2);
    IntentData memory intentData =
      _saleIntent(_saleStep(aOther, TAKE + 2, 0), _budgets(TAKE + 2), 0);

    _runRescue(intentData, _sale(TAKE, 0, 0));
    assertEq(hook.taken(INTENT_HASH, aOther), TAKE - 2, 'measured take is inside the headroom');
  }

  function test_twoWeiOfATokenHeadroomFitsUnderCapAndBudgetAtTheTake() public {
    // Arrange: aToken revision 5 debits the user up to 2 wei more than the take
    MockAToken(aOther).setRoundingWei(2);
    IntentData memory intentData =
      _saleIntent(_saleStep(aOther, TAKE + 2, 0), _budgets(TAKE + 2), 0);

    _runRescue(intentData, _sale(TAKE, 0, 0));
    assertEq(hook.taken(INTENT_HASH, aOther), TAKE + 2, 'measured take includes the rounding');
  }

  function test_revertsWhenRoundingTakesTheSaleOverACapWithoutHeadroom() public {
    // Arrange: a cap of take + 1 leaves less than the 2 wei the transfer can round
    MockAToken(aOther).setRoundingWei(2);
    IntentData memory intentData =
      _saleIntent(_saleStep(aOther, TAKE + 1, 0), _budgets(FULL_BUDGET), 0);

    vm.expectRevert(
      abi.encodeWithSelector(KSLiquidationProtectionHook.CapExceeded.selector, TAKE + 2, TAKE + 1)
    );
    _runRescue(intentData, _sale(TAKE, 0, 0));
  }

  // --- after-check: restore and price -------------------------------------------------------

  function test_revertsWhenSaleDoesNotRaiseHealthFactor() public {
    pool.setRepayIsNoop(true);
    IntentData memory intentData = _saleIntent(_saleStep(aOther, 0, 0), _budgets(FULL_BUDGET), 0);

    vm.expectRevert(
      abi.encodeWithSelector(KSLiquidationProtectionHook.HFNotRaised.selector, 1.28e18, 1.12e18)
    );
    _runRescue(intentData, _sale(TAKE, 0, 0));
  }

  function test_revertsWhenSaleOverRestoresHealthFactor() public {
    // Arrange: selling 0.9 WETH takes HF to 1.55, above 1.5 plus the tolerance
    IntentData memory intentData = _saleIntent(_saleStep(aOther, 0, 0), _budgets(FULL_BUDGET), 0);

    vm.expectRevert(
      abi.encodeWithSelector(
        KSLiquidationProtectionHook.HFAboveRestoreLimit.selector, 1.55e18, RESTORE_HF + TOLERANCE
      )
    );
    _runRescue(intentData, _sale(0.9e18, 0, 0));
  }

  function test_revertsWhenSaleFetchesLessThanTheFloor() public {
    // Arrange: the swap pays 750 for 0.5 WETH worth 1000; HF still rises, so only the floor fails
    swapRouter.setRate(1500e6);
    IntentData memory intentData = _saleIntent(_saleStep(aOther, 0, 0), _budgets(FULL_BUDGET), 0);

    vm.expectRevert(
      abi.encodeWithSelector(
        KSLiquidationProtectionHook.SalePriceBelowFloor.selector, 750e8, 1000e8
      )
    );
    _runRescue(intentData, _sale(TAKE, 0, 0));
  }

  function test_refundToTheWalletCountsTowardTheFloor() public {
    // Arrange: USDC debt 600 against a sale of 1000; 400 comes back to the wallet. The floor of
    // 1000 holds only if the refund counts. A WETH debt keeps HF finite; the band is widened.
    pool.setDebt(user, 600e6);
    pool.setDebtOf(address(otherToken), user, 2e18);
    ProtectionStep memory step = _saleStep(aOther, 0, 0);
    step.conditions = _band(0, 2e18, 0, START_TIME + 30 days);
    uint256 walletBefore = usdc.balanceOf(user);

    _runRescue(_saleIntent(step, _budgets(FULL_BUDGET), 0), _sale(TAKE, 0, 0));

    assertEq(pool.debtOf(user), 0, 'USDC debt repaid in full');
    assertEq(usdc.balanceOf(user) - walletBefore, 400e6, 'the rest refunded to the wallet');
  }

  // --- after-check: only what the sale produced counts (review, 7 Dec 2026) -------------

  function test_walletInflowDuringTheSwapDoesNotCountAsProceeds() public {
    // Arrange: the user has an open order selling 250 of another token for 250 USDC; the route
    // pays 750 USDC for 0.5 WETH worth 1000 and fills that order on the way
    ERC20Mock orderToken = new ERC20Mock();
    MockOrderBook book = new MockOrderBook();
    orderToken.mint(user, 250e18);
    vm.prank(user);
    orderToken.approve(address(book), type(uint256).max);
    vm.prank(address(swapRouter));
    usdc.approve(address(book), type(uint256).max);
    swapRouter.setRate(1500e6);
    swapRouter.setReenter(
      address(book),
      abi.encodeCall(MockOrderBook.fill, (user, address(orderToken), 250e18, address(usdc), 250e6))
    );
    IntentData memory intentData = _saleIntent(_saleStep(aOther, 0, 0), _budgets(FULL_BUDGET), 0);

    // Act & Assert: only the 750 the sale repaid counts against the floor of 1000
    vm.expectRevert(
      abi.encodeWithSelector(
        KSLiquidationProtectionHook.SalePriceBelowFloor.selector, 750e8, 1000e8
      )
    );
    _runRescue(intentData, _sale(TAKE, 0, 0));
  }

  function test_liquidationDuringTheSwapDoesNotPayForTheTake() public {
    // Arrange: 4 WETH (8000) + 6000 USDC collateral, 11,500 USDC debt (HF 0.974). The route pays
    // 1 USDC per WETH and liquidates the user on the way (repays 5000, seizes 5250 USDC)
    pool.setCollateral(user, 6000e6);
    pool.setDebt(user, 11_500e6);
    MockLiquidator liquidator = new MockLiquidator(pool, IERC20(address(usdc)));
    usdc.mint(address(liquidator), 5000e6);
    swapRouter.setRate(1e6);
    swapRouter.setReenter(
      address(liquidator), abi.encodeCall(MockLiquidator.liquidate, (user, 5000e6, 5250e6))
    );
    IntentData memory intentData = _saleIntent(_saleStep(aOther, 0, 0), _budgets(FULL_BUDGET), 0);

    // Act & Assert: the sale repaid 0.30 USDC for 0.3 WETH worth 600
    vm.expectRevert(
      abi.encodeWithSelector(KSLiquidationProtectionHook.SalePriceBelowFloor.selector, 0.3e8, 600e8)
    );
    _runRescue(intentData, _sale(0.3e18, 0, 0));
  }

  // --- the action's own balances (review, 7 Dec 2026) -----------------------------------

  function test_saleCannotSpendCollateralParkedInTheAction() public {
    // Arrange: 1 WETH sits in the action. The operator borrows 1 WETH, takes 1 wei of aToken, and
    // routes the sale to itself; the parked WETH would repay the loan
    otherToken.mint(address(action), 1e18);
    RepayWithCollateralParams memory p =
      _saleParams(address(otherToken), address(usdc), 1, 0, SOURCE_MORPHO);
    p.flashAmount = 1e18;
    p.swapData =
      abi.encodeCall(MockSwapRouter.swap, (address(otherToken), address(usdc), 1e18, sink));
    IntentData memory intentData = _saleIntent(_saleStep(aOther, 0, 0), _budgets(FULL_BUDGET), 0);

    // Act & Assert: the loan was repaid from the parked WETH, so the action's balance fell
    vm.expectRevert(
      abi.encodeWithSelector(
        KSLiquidationProtectionAction.ActionBalanceFell.selector, address(otherToken), 1, 1e18
      )
    );
    _runRescue(intentData, _saleWith(p, 0));
  }

  // --- the flash-loan callback ---------------------------------------------------------------

  function test_forgedCallbackWhileTheLoanIsOpenReverts() public {
    // Arrange: the adapter calls back first with data the action did not open (take + 1)
    flashAdapter.setForgeCallback(true);
    IntentData memory intentData = _saleIntent(_saleStep(aOther, 0, 0), _budgets(FULL_BUDGET), 0);

    vm.expectRevert(KSLiquidationProtectionAction.NotFlashLoanCallback.selector);
    _runRescue(intentData, _sale(TAKE, 0, 0));
  }

  function test_revertsWhenTheAdapterNeverCallsBack() public {
    flashAdapter.setSkipCallback(true);
    IntentData memory intentData = _saleIntent(_saleStep(aOther, 0, 0), _budgets(FULL_BUDGET), 0);

    vm.expectRevert(KSLiquidationProtectionAction.LoanNotClosed.selector);
    _runRescue(intentData, _sale(TAKE, 0, 0));
  }

  function test_revertsWhenTheSwapReturnsLessThanTheMinimum() public {
    // Arrange: the route returns 1000 USDC; the call asks for at least 1001
    RepayWithCollateralParams memory p =
      _saleParams(address(otherToken), address(usdc), TAKE, 0, SOURCE_MORPHO);
    p.minSaleOut = 1001e6;
    IntentData memory intentData = _saleIntent(_saleStep(aOther, 0, 0), _budgets(FULL_BUDGET), 0);

    vm.expectRevert(
      abi.encodeWithSelector(
        KSLiquidationProtectionAction.SaleBelowMinimum.selector, 1000e6, 1001e6
      )
    );
    _runRescue(intentData, _saleWith(p, 0));
  }

  function test_revertsOnAnUnknownLender() public {
    RepayWithCollateralParams memory p =
      _saleParams(address(otherToken), address(usdc), TAKE, 0, SOURCE_MORPHO);
    p.source = 2;
    IntentData memory intentData = _saleIntent(_saleStep(aOther, 0, 0), _budgets(FULL_BUDGET), 0);

    vm.expectRevert(
      abi.encodeWithSelector(KSLiquidationProtectionAction.UnsupportedSource.selector, 2)
    );
    _runRescue(intentData, _saleWith(p, 0));
  }

  function test_revertsWhenTheSaleDoesNotPayTheLoanBack() public {
    // Arrange: the take is 1 wei short of the 0.5 WETH loan, so the adapter cannot settle
    RepayWithCollateralParams memory p =
      _saleParams(address(otherToken), address(usdc), TAKE, 0, SOURCE_MORPHO);
    p.takeAmount = TAKE - 1;
    IntentData memory intentData = _saleIntent(_saleStep(aOther, 0, 0), _budgets(FULL_BUDGET), 0);

    vm.expectRevert(_transferShort(address(otherToken), TAKE - 1, TAKE));
    _runRescue(intentData, _saleWith(p, 0));
  }

  /// @dev the revert of the action's transfer to the adapter when it holds `balance` of `needed`
  function _transferShort(address token, uint256 balance, uint256 needed)
    internal
    view
    returns (bytes memory)
  {
    return abi.encodeWithSelector(
      CustomRevert.WrappedError.selector,
      token,
      IERC20.transfer.selector,
      abi.encodeWithSelector(
        IERC20Errors.ERC20InsufficientBalance.selector, address(action), balance, needed
      ),
      abi.encodePacked(bytes4(keccak256('ERC20TransferFailed()')))
    );
  }

  // --- fuzz --------------------------------------------------------------------------------

  /// @dev a sale of 0.5 WETH (worth 1000) at `rate` USDC per WETH passes the floor exactly when
  ///      its proceeds are worth at least 1000 less the slippage. The rate range keeps HF rising
  ///      and under the restore limit, so the floor is the only check that can fail.
  function testFuzz_saleClearsTheFloorOnlyWhenItsProceedsDo(uint256 rate, uint256 slippageBps)
    public
  {
    rate = bound(rate, 1500e6, 2400e6);
    slippageBps = bound(slippageBps, 0, 10_000);
    swapRouter.setRate(rate);
    IntentData memory intentData =
      _saleIntent(_saleStep(aOther, 0, 0), _budgets(FULL_BUDGET), slippageBps);
    uint256 proceedsBase = (TAKE * rate / 1e18) * 1e8 / 1e6;
    uint256 floor = 1000e8 * (10_000 - slippageBps) / 10_000;

    if (proceedsBase < floor) {
      vm.expectRevert(
        abi.encodeWithSelector(
          KSLiquidationProtectionHook.SalePriceBelowFloor.selector, proceedsBase, floor
        )
      );
    }
    _runRescue(intentData, _sale(TAKE, 0, 0));
  }

  /// @dev takes between 0.3 and 0.8 WETH keep HF rising and under the restore limit. The take is
  ///      rounded to what USDC's 6 decimals can repay, so a sale at the oracle price meets a floor
  ///      with no slippage; finer takes lose a fraction of a cent to that rounding.
  function testFuzz_saleTakeIsHeldToTheCap(uint256 take, uint256 cap) public {
    take = bound(take, 0.3e18, 0.8e18) / 1e12 * 1e12;
    cap = bound(cap, 1, 1e18);
    IntentData memory intentData = _saleIntent(_saleStep(aOther, cap, 0), _budgets(FULL_BUDGET), 0);

    if (take > cap) {
      vm.expectRevert(
        abi.encodeWithSelector(KSLiquidationProtectionHook.CapExceeded.selector, take, cap)
      );
    }
    _runRescue(intentData, _sale(take, 0, 0));

    if (take <= cap) assertEq(hook.taken(INTENT_HASH, aOther), take, 'take recorded');
  }

  // --- after-check: cap, budget and share --------------------------------------------------

  function test_revertsWhenSaleTakesAboveCap() public {
    IntentData memory intentData =
      _saleIntent(_saleStep(aOther, 0.4e18, 0), _budgets(FULL_BUDGET), 0);

    vm.expectRevert(
      abi.encodeWithSelector(KSLiquidationProtectionHook.CapExceeded.selector, TAKE, 0.4e18)
    );
    _runRescue(intentData, _sale(TAKE, 0, 0));
  }

  function test_saleTakingExactlyTheCapPasses() public {
    _runRescue(_saleIntent(_saleStep(aOther, TAKE, 0), _budgets(FULL_BUDGET), 0), _sale(TAKE, 0, 0));
    assertEq(hook.taken(INTENT_HASH, aOther), TAKE, 'taken at the cap');
  }

  function test_revertsWhenSaleTakesOneWeiAboveCap() public {
    IntentData memory intentData =
      _saleIntent(_saleStep(aOther, TAKE - 1, 0), _budgets(FULL_BUDGET), 0);

    vm.expectRevert(
      abi.encodeWithSelector(KSLiquidationProtectionHook.CapExceeded.selector, TAKE, TAKE - 1)
    );
    _runRescue(intentData, _sale(TAKE, 0, 0));
  }

  function test_revertsWhenSaleTakesAboveTakeBudget() public {
    IntentData memory intentData = _saleIntent(_saleStep(aOther, 0, 0), _budgets(0.4e18), 0);

    vm.expectRevert(
      abi.encodeWithSelector(KSLiquidationProtectionHook.SaleTakesTooMuch.selector, TAKE, 0.4e18)
    );
    _runRescue(intentData, _sale(TAKE, 0, 0));
  }

  function test_saleTakingExactlyTheBudgetPasses() public {
    _runRescue(_saleIntent(_saleStep(aOther, 0, 0), _budgets(TAKE), 0), _sale(TAKE, 0, 0));
    assertEq(hook.taken(INTENT_HASH, aOther), TAKE, 'taken at the budget');
  }

  function test_revertsWhenSaleOneWeiAboveTakeBudget() public {
    IntentData memory intentData = _saleIntent(_saleStep(aOther, 0, 0), _budgets(TAKE - 1), 0);

    vm.expectRevert(
      abi.encodeWithSelector(KSLiquidationProtectionHook.SaleTakesTooMuch.selector, TAKE, TAKE - 1)
    );
    _runRescue(intentData, _sale(TAKE, 0, 0));
  }

  function test_revertsWhenSaleOverCumBudgetShare() public {
    IntentData memory intentData = _saleIntent(_saleStep(aOther, 0, 3000), _budgets(1e18), 0);

    vm.expectRevert(
      abi.encodeWithSelector(KSLiquidationProtectionHook.SaleShareExceeded.selector, TAKE, 0.3e18)
    );
    _runRescue(intentData, _sale(TAKE, 0, 0));
  }

  function test_saleTakingExactlyTheShareLimitPasses() public {
    _runRescue(_saleIntent(_saleStep(aOther, 0, 5000), _budgets(TAKE * 2), 0), _sale(TAKE, 0, 0));
    assertEq(hook.taken(INTENT_HASH, aOther), TAKE, 'taken at the share');
  }

  function test_revertsWhenSaleOneWeiOverShareLimit() public {
    IntentData memory intentData = _saleIntent(_saleStep(aOther, 0, 4999), _budgets(1e18), 0);

    vm.expectRevert(
      abi.encodeWithSelector(
        KSLiquidationProtectionHook.SaleShareExceeded.selector, TAKE, 0.4999e18
      )
    );
    _runRescue(intentData, _sale(TAKE, 0, 0));
  }

  // --- after-check: fee, leftovers, aTokens --------------------------------------------------

  function test_revertsWhenRouterFeeBalanceFell() public {
    // Arrange: the router holds 1 wei, receives the fee, then loses fee + 1; its balance ends at 0
    otherToken.mint(address(router), 1);
    uint256 fee = TAKE * 1000 / 1e6;
    router.setSideTransfer(address(otherToken), sink, fee + 1);
    IntentData memory intentData = _saleIntent(_saleStep(aOther, 0, 0), _budgets(FULL_BUDGET), 0);

    vm.expectRevert(
      abi.encodeWithSelector(KSLiquidationProtectionHook.SaleFeeNotReceived.selector, 0, fee)
    );
    _runRescue(intentData, _sale(TAKE, 1000, 0));
  }

  function test_revertsWhenRouterReceivesFeeOneWeiShort() public {
    // Arrange: the router holds 1 wei, receives the fee, then loses 1 wei
    otherToken.mint(address(router), 1);
    uint256 fee = TAKE * 1000 / 1e6;
    router.setSideTransfer(address(otherToken), sink, 1);
    IntentData memory intentData = _saleIntent(_saleStep(aOther, 0, 0), _budgets(FULL_BUDGET), 0);

    vm.expectRevert(
      abi.encodeWithSelector(KSLiquidationProtectionHook.SaleFeeNotReceived.selector, fee - 1, fee)
    );
    _runRescue(intentData, _sale(TAKE, 1000, 0));
  }

  function test_revertsWhenActionKeepsCollateralAfterTheSale() public {
    // Arrange: the router leaves 1 wei of collateral in the action after the sale
    otherToken.mint(address(router), 1);
    router.setSideTransfer(address(otherToken), address(action), 1);
    IntentData memory intentData = _saleIntent(_saleStep(aOther, 0, 0), _budgets(FULL_BUDGET), 0);

    vm.expectRevert(
      abi.encodeWithSelector(KSLiquidationProtectionHook.ActionKeptTokens.selector, 1, 0)
    );
    _runRescue(intentData, _sale(TAKE, 0, 0));
  }

  function test_aTokensSentToTheUserOutsideTheActionLeaveTheTakeAsMeasured() public {
    // Arrange: after the action, the router hands the user 0.1 aWETH (HF stays in the window)
    pool.setCollateralOf(address(otherToken), address(router), 0.1e18);
    router.setSideTransfer(aOther, user, 0.1e18);
    IntentData memory intentData = _saleIntent(_saleStep(aOther, 0, 0), _budgets(FULL_BUDGET), 0);

    _runRescue(intentData, _sale(TAKE, 0, 0));

    assertEq(hook.taken(INTENT_HASH, aOther), TAKE, 'the take the action measured');
    assertEq(IERC20(aOther).balanceOf(user), 3.6e18, '4 - 0.5 taken + 0.1 received');
  }

  function test_aTokensReachingTheWalletDuringTheSwapDoNotHideTheTake() public {
    // Arrange (second review pass, 7 Dec 2026): the user has an open order buying 0.25 aWETH for
    // 500 of another token. The route holds 0.25 aWETH and fills that order during the swap, while
    // the action takes 0.75 aWETH against a signed cap and budget of 0.5
    uint256 cap = 0.5e18;
    uint256 take = 0.75e18;
    ERC20Mock orderToken = new ERC20Mock();
    MockOrderBook book = new MockOrderBook();
    orderToken.mint(user, 500e18);
    vm.prank(user);
    orderToken.approve(address(book), type(uint256).max);
    pool.setCollateralOf(address(otherToken), address(swapRouter), 0.25e18);
    vm.prank(address(swapRouter));
    IERC20(aOther).approve(address(book), type(uint256).max);
    swapRouter.setRate(1_333_333_334);
    swapRouter.setReenter(
      address(book),
      abi.encodeCall(MockOrderBook.fill, (user, address(orderToken), 500e18, aOther, 0.25e18))
    );
    IntentData memory intentData = _saleIntent(_saleStep(aOther, cap, 0), _budgets(cap), 0);

    // Act & Assert: the hook sees the whole 0.75 the action took, not the 0.5 the wallet lost
    vm.expectRevert(
      abi.encodeWithSelector(KSLiquidationProtectionHook.CapExceeded.selector, take, cap)
    );
    _runRescue(intentData, _sale(take, 0, 0));
  }

  function test_revertsWhenSaleTakesATokenOfAnotherReserve() public {
    // Arrange: collateral USDC has aUSDC, which is not the step's aToken
    IntentData memory intentData = _saleIntent(_saleStep(aOther, 0, 0), _budgets(FULL_BUDGET), 0);

    vm.expectRevert(
      abi.encodeWithSelector(KSLiquidationProtectionHook.TokenMismatch.selector, aUsdc, aOther)
    );
    _runRescue(intentData, _saleFor(address(usdc), address(usdc), TAKE, 0, SOURCE_MORPHO));
  }

  function test_revertsWhenSaleHasNoTakeBudgetForTheAToken() public {
    IntentData memory intentData = _saleIntent(_saleStep(aOther, 0, 0), new TokenBudget[](0), 0);

    vm.expectRevert(
      abi.encodeWithSelector(KSLiquidationProtectionHook.UnknownTakeBudget.selector, aOther)
    );
    _runRescue(intentData, _sale(TAKE, 0, 0));
  }

  function test_revertsWhenSaleNamesAnotherUserAsBeneficiary() public {
    RepayWithCollateralParams memory p =
      _saleParams(address(otherToken), address(usdc), TAKE, 0, SOURCE_MORPHO);
    p.user = operator;
    IntentData memory intentData = _saleIntent(_saleStep(aOther, 0, 0), _budgets(FULL_BUDGET), 0);

    vm.expectRevert(abi.encodeWithSelector(KSLiquidationProtectionHook.CallDataMismatch.selector));
    _runRescue(intentData, _saleWith(p, 0));
  }

  function test_revertsWhenMaxSlippageIsAboveTheWholeValue() public {
    IntentData memory intentData =
      _saleIntent(_saleStep(aOther, 0, 0), _budgets(FULL_BUDGET), 10_001);

    vm.expectRevert(
      abi.encodeWithSelector(KSLiquidationProtectionHook.InvalidSlippage.selector, 10_001)
    );
    _runRescue(intentData, _sale(TAKE, 0, 0));
  }

  function test_revertsWhenSaleFeeDoesNotMatchTheRate() public {
    RepayWithCollateralParams memory p =
      _saleParams(address(otherToken), address(usdc), TAKE, 0, SOURCE_MORPHO);
    p.fee = 1;
    IntentData memory intentData = _saleIntent(_saleStep(aOther, 0, 0), _budgets(FULL_BUDGET), 0);

    vm.expectRevert(
      abi.encodeWithSelector(KSLiquidationProtectionHook.FeeMismatch.selector, 1, TAKE * 1000 / 1e6)
    );
    _runRescue(intentData, _saleWith(p, 1000));
  }

  // --- gap, fire limit, re-entry ------------------------------------------------------------

  function test_revertsWhenSecondSaleComesBeforeMinGap() public {
    IntentData memory intentData = _saleIntent(_saleStep(aOther, 0, 0), _budgets(FULL_BUDGET), 0);
    _runRescue(intentData, _sale(TAKE, 0, 0));

    vm.expectRevert(
      abi.encodeWithSelector(
        KSLiquidationProtectionHook.MinGapNotElapsed.selector, START_TIME, MIN_GAP
      )
    );
    _runRescue(intentData, _sale(0.2e18, 0, 0));
  }

  function test_revertsWhenSaleFireLimitIsReached() public {
    // Arrange: the band is wide enough for the second sale; the second fire is over the limit
    ProtectionStep memory step = _saleStep(aOther, 0, 0);
    step.conditions = _band(0, 2e18, 0, START_TIME + 30 days);
    step.minGap = 0;
    step.fireLimit = 1;
    IntentData memory intentData = _saleIntent(step, _budgets(FULL_BUDGET), 0);
    _runRescue(intentData, _sale(TAKE, 0, 0));

    vm.expectRevert(
      abi.encodeWithSelector(KSLiquidationProtectionHook.FireLimitReached.selector, 1)
    );
    _runRescue(intentData, _sale(0.2e18, 0, 0));
  }

  // One transaction: the hook's call record is transient, and forge 1.8 runs each top-level call
  // as its own transaction by default
  /// forge-config: default.isolate = false
  function test_revertsOnSecondSaleBeforeCheckInOneTransaction() public {
    IntentData memory intentData = _saleIntent(_saleStep(aOther, 0, 0), _budgets(FULL_BUDGET), 0);
    ActionData memory actionData = _sale(TAKE, 0, 0);

    vm.startPrank(address(router));
    hook.beforeExecution(INTENT_HASH, intentData, actionData);
    vm.expectRevert(KSLiquidationProtectionHook.CallInFlight.selector);
    hook.beforeExecution(INTENT_HASH, intentData, actionData);
    vm.stopPrank();
  }

  // --- builders -----------------------------------------------------------------------------

  function _budgets(uint256 amount) internal view returns (TokenBudget[] memory budgets) {
    return _budgetsFor(aOther, amount);
  }

  function _budgetsFor(address aToken, uint256 amount)
    internal
    pure
    returns (TokenBudget[] memory budgets)
  {
    budgets = new TokenBudget[](1);
    budgets[0] = TokenBudget({token: aToken, amount: amount});
  }

  function _saleStep(address aToken, uint256 maxAmount, uint16 cumBudgetBps)
    internal
    view
    returns (ProtectionStep memory step)
  {
    step = _step(SALE_SELECTOR_ID, 0, HF_BAND_MAX, 0, START_TIME + 30 days);
    step.token = aToken;
    step.maxAmount = maxAmount;
    step.cumBudgetBps = cumBudgetBps;
  }

  function _saleIntent(
    ProtectionStep memory step,
    TokenBudget[] memory budgets,
    uint256 slippageBps
  ) internal view returns (IntentData memory data) {
    ProtectionStep[] memory steps = new ProtectionStep[](1);
    steps[0] = step;
    bytes4[] memory selectors = new bytes4[](3);
    selectors[0] = IKSLiquidationProtectionAction.repay.selector;
    selectors[1] = IKSLiquidationProtectionAction.supply.selector;
    selectors[2] = IKSLiquidationProtectionAction.repayWithCollateral.selector;
    data = _intentWithSelectors(steps, selectors, address(usdc));

    LiquidationProtectionHookData memory hookData =
      abi.decode(data.coreData.hookIntentData, (LiquidationProtectionHookData));
    hookData.takeBudgets = budgets;
    hookData.maxSlippageBps = slippageBps;
    data.coreData.hookIntentData = abi.encode(hookData);
  }

  /// @dev a sale of `take` WETH-like aTokens against USDC debt, fee at `feeRate` per 1e6
  function _sale(uint256 take, uint256 feeRate, uint8 source)
    internal
    view
    returns (ActionData memory)
  {
    return _saleFor(address(otherToken), address(usdc), take, feeRate, source);
  }

  function _saleFor(
    address collateral,
    address debtAsset,
    uint256 take,
    uint256 feeRate,
    uint8 source
  ) internal view returns (ActionData memory) {
    return _saleWith(_saleParams(collateral, debtAsset, take, feeRate, source), feeRate);
  }

  function _saleParams(
    address collateral,
    address debtAsset,
    uint256 take,
    uint256 feeRate,
    uint8 source
  ) internal view returns (RepayWithCollateralParams memory p) {
    uint256 fee = take * feeRate / 1e6;
    uint256 flash = take - fee;
    // an Aave loan costs a premium on top, which the take must also cover
    if (source == SOURCE_AAVE) flash = flash * 1e4 / (1e4 + flashAdapter.aavePremiumBps());
    p.user = user;
    p.collateral = collateral;
    p.debtAsset = debtAsset;
    p.source = source;
    p.flashAmount = flash;
    p.takeAmount = take;
    p.fee = fee;
    if (collateral != debtAsset) {
      p.swapData =
        abi.encodeCall(MockSwapRouter.swap, (collateral, debtAsset, flash, address(action)));
    }
  }

  function _saleWith(RepayWithCollateralParams memory p, uint256 feeRate)
    internal
    view
    returns (ActionData memory data)
  {
    data = _action(SALE_SELECTOR_ID, abi.encode(p), 0, feeRate, 0);
    data.erc20Ids = new uint256[](0);
    data.erc20Amounts = new uint256[](0);
    data.approvalFlags = 0;
  }
}

