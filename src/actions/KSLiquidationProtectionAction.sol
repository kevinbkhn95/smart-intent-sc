// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {IAavePool} from '../interfaces/aave/IAavePool.sol';
import {
  IKSLiquidationProtectionAction,
  RepayWithCollateralParams
} from '../interfaces/actions/IKSLiquidationProtectionAction.sol';
import {IKSLiquidationProtectionHook} from '../interfaces/hooks/IKSLiquidationProtectionHook.sol';
import {
  FLASH_SOURCE_AAVE_V3,
  FLASH_SOURCE_MORPHO_BLUE,
  IFlashLoanAdapter
} from '../interfaces/zap/IFlashLoanAdapter.sol';
import {BoolAddress, toBoolAddress} from '../types/BoolAddress.sol';

import {TokenHelper} from 'ks-common-sc/src/libraries/token/TokenHelper.sol';

import {
  ReentrancyGuardTransient
} from 'openzeppelin-contracts/contracts/utils/ReentrancyGuardTransient.sol';

/**
 * @title KSLiquidationProtectionAction
 * @notice Repays, supplies, or repays with collateral for the user on Aave v3, for a rescue the
 *         hook has checked (TDD 2.5; Repay With Collateral page)
 * @dev No owner, no upgrade: every address is fixed at deployment. Each call must be the one the
 *      hook recorded in the same transaction (`useCall`); a flash-loan callback acts only on the
 *      loan this contract opened in that transaction. A repay or supply pulls from its caller: the
 *      router's forwarder, or the router when it has none, so a forwarder change needs no redeploy.
 */
contract KSLiquidationProtectionAction is IKSLiquidationProtectionAction, ReentrancyGuardTransient {
  using TokenHelper for address;

  error InvalidAddress();
  error InvalidRateMode(uint256 rateMode);
  error UnsupportedSource(uint8 source);
  error NotFlashLoanCallback();
  error LoanNotClosed();
  error SwapFailed(bytes reason);
  error SaleBelowMinimum(uint256 out, uint256 minOut);
  error ActionBalanceFell(address token, uint256 balance, uint256 balanceBefore);

  uint256 internal constant VARIABLE_RATE = 2;
  uint8 internal constant SOURCE_MORPHO_BLUE = 0;
  uint8 internal constant SOURCE_AAVE_V3 = 1;

  /// @notice the Aave v3 Pool the position sits in
  IAavePool public immutable POOL;
  /// @notice the Liquidation Protection hook whose before-check authorizes each call
  IKSLiquidationProtectionHook public immutable HOOK;
  /// @notice the Smart Intent router, which receives the sale fee
  address public immutable ROUTER;
  /// @notice the shared zap FlashLoanAdapter
  address public immutable FLASH_ADAPTER;
  /// @notice Morpho Blue, the first lender
  address public immutable MORPHO;
  /// @notice the aggregator the sale is routed through
  address public immutable SWAP_ROUTER;

  /// @dev the loan this transaction opened; zero when none is open
  bytes32 internal transient openLoan;
  /// @dev the debt the open loan's callback repaid, reported by repayWithCollateral
  uint256 internal transient saleRepaid;
  /// @dev the aTokens the open loan's callback took from the user, reported by repayWithCollateral
  uint256 internal transient saleTaken;

  constructor(
    address pool,
    address hook,
    address router,
    address flashAdapter,
    address morpho,
    address swapRouter
  ) {
    if (
      pool == address(0) || hook == address(0) || router == address(0) || flashAdapter == address(0)
        || morpho == address(0) || swapRouter == address(0)
    ) {
      revert InvalidAddress();
    }
    POOL = IAavePool(pool);
    HOOK = IKSLiquidationProtectionHook(hook);
    ROUTER = router;
    FLASH_ADAPTER = flashAdapter;
    MORPHO = morpho;
    SWAP_ROUTER = swapRouter;
  }

  /// @inheritdoc IKSLiquidationProtectionAction
  function repay(address asset, uint256 amount, uint256 rateMode, address user) external {
    HOOK.useCall(keccak256(msg.data[4:]));
    if (rateMode != VARIABLE_RATE) revert InvalidRateMode(rateMode);

    uint256 balanceBefore = asset.balanceOf(address(this));
    _pullFromCaller(asset, amount);

    asset.forceApprove(address(POOL), amount);
    POOL.repay(asset, amount, rateMode, user);
    asset.forceApprove(address(POOL), 0);

    _refundRemainder(asset, balanceBefore, user);
  }

  /// @inheritdoc IKSLiquidationProtectionAction
  function supply(address asset, uint256 amount, address user) external {
    HOOK.useCall(keccak256(msg.data[4:]));

    uint256 balanceBefore = asset.balanceOf(address(this));
    _pullFromCaller(asset, amount);

    asset.forceApprove(address(POOL), amount);
    POOL.supply(asset, amount, user, 0);
    asset.forceApprove(address(POOL), 0);

    _refundRemainder(asset, balanceBefore, user);
  }

  /// @inheritdoc IKSLiquidationProtectionAction
  function repayWithCollateral(RepayWithCollateralParams calldata p)
    external
    nonReentrant
    returns (uint256 repaid, uint256 refunded, uint256 aTokensTaken)
  {
    HOOK.useCall(keccak256(msg.data[4:]));

    uint256 collateralBefore = p.collateral.balanceOf(address(this));
    uint256 debtBefore = p.debtAsset.balanceOf(address(this));

    bytes memory data = abi.encode(p);
    openLoan = keccak256(data);
    IFlashLoanAdapter(FLASH_ADAPTER).flashLoan(_flashContext(p.source), _lenderParams(p), data);
    require(openLoan == bytes32(0), LoanNotClosed());

    repaid = saleRepaid;
    aTokensTaken = saleTaken;
    saleRepaid = 0;
    saleTaken = 0;
    refunded = _settle(p.debtAsset, debtBefore, p.user);
    if (p.collateral != p.debtAsset) _settle(p.collateral, collateralBefore, p.user);
  }

  /// @notice Flash-loan callback: sells the borrowed collateral, repays, takes the aTokens, pays back
  /// @dev Reverts unless the adapter calls back on the loan this contract opened
  function receiveFlashLoan(
    address[] calldata tokens,
    uint256[] calldata amounts,
    bytes calldata data
  ) external {
    require(
      msg.sender == FLASH_ADAPTER && openLoan != bytes32(0) && openLoan == keccak256(data),
      NotFlashLoanCallback()
    );
    openLoan = bytes32(0);

    RepayWithCollateralParams memory p = abi.decode(data, (RepayWithCollateralParams));
    require(tokens.length == 1 && tokens[0] == p.collateral, NotFlashLoanCallback());

    uint256 out = p.debtAsset == p.collateral ? p.flashAmount : _sell(p);
    _repayAndTake(p, out, amounts[0]);
  }

  /// @dev sells exactly `flashAmount` of collateral; the output is the debt token's balance change
  function _sell(RepayWithCollateralParams memory p) internal returns (uint256 out) {
    uint256 debtBefore = p.debtAsset.balanceOf(address(this));

    p.collateral.forceApprove(SWAP_ROUTER, p.flashAmount);
    (bool ok, bytes memory ret) = SWAP_ROUTER.call(p.swapData);
    p.collateral.forceApprove(SWAP_ROUTER, 0);
    if (!ok) revert SwapFailed(ret);

    out = p.debtAsset.balanceOf(address(this)) - debtBefore;
    require(out >= p.minSaleOut, SaleBelowMinimum(out, p.minSaleOut));
  }

  /// @dev repays `out` of debt, takes and withdraws the aTokens, pays the fee and the loan back
  function _repayAndTake(RepayWithCollateralParams memory p, uint256 out, uint256 loanRepay)
    internal
  {
    p.debtAsset.forceApprove(address(POOL), out);
    saleRepaid = POOL.repay(p.debtAsset, out, VARIABLE_RATE, p.user);
    p.debtAsset.forceApprove(address(POOL), 0);

    address aToken = POOL.getReserveAToken(p.collateral);
    uint256 aTokenBefore = aToken.balanceOf(address(this));
    uint256 userBefore = aToken.balanceOf(p.user);
    aToken.safeTransferFrom(p.user, address(this), p.takeAmount);
    // what the user lost to this transfer, rounding included; measured here, not across the swap
    uint256 debited = userBefore - aToken.balanceOf(p.user);
    POOL.withdraw(p.collateral, aToken.balanceOf(address(this)) - aTokenBefore, address(this));
    saleTaken = debited - _refundRemainder(aToken, aTokenBefore, p.user);

    p.collateral.safeTransfer(ROUTER, p.fee);
    p.collateral.safeTransfer(FLASH_ADAPTER, loanRepay);
  }

  /// @dev the adapter's context: the lender's source in the high bits, receiver type NORMAL (0)
  function _flashContext(uint8 source) internal pure returns (uint256) {
    if (source == SOURCE_MORPHO_BLUE) return FLASH_SOURCE_MORPHO_BLUE << 8;
    if (source == SOURCE_AAVE_V3) return FLASH_SOURCE_AAVE_V3 << 8;
    revert UnsupportedSource(source);
  }

  /// @dev the adapter's lender parameters, ABI-encoded as the adapter decodes them
  function _lenderParams(RepayWithCollateralParams calldata p)
    internal
    view
    returns (bytes memory)
  {
    if (p.source == SOURCE_MORPHO_BLUE) {
      return abi.encode(MORPHO, toBoolAddress(true, p.collateral), p.flashAmount);
    }
    uint256[] memory tokenInfos = new uint256[](1);
    tokenInfos[0] = BoolAddress.unwrap(toBoolAddress(true, p.collateral));
    uint256[] memory amounts = new uint256[](1);
    amounts[0] = p.flashAmount;
    return abi.encode(address(POOL), tokenInfos, amounts);
  }

  /// @dev pulls exactly `amount`, the net amount the router moved to the caller: its forwarder,
  ///      which the router alone can call, or the router itself when it has no forwarder
  function _pullFromCaller(address asset, uint256 amount) internal {
    asset.safeTransferFrom(msg.sender, address(this), amount);
  }

  /// @dev sends back what this call left over, not what was here before the call
  function _refundRemainder(address asset, uint256 balanceBefore, address user)
    internal
    returns (uint256 refund)
  {
    uint256 balanceAfter = asset.balanceOf(address(this));
    if (balanceAfter > balanceBefore) {
      refund = balanceAfter - balanceBefore;
      asset.safeTransfer(user, refund);
    }
  }

  /// @dev a sale may not spend tokens that were in the action before it; refunds what it left over
  function _settle(address asset, uint256 balanceBefore, address user)
    internal
    returns (uint256 refund)
  {
    uint256 balance = asset.balanceOf(address(this));
    require(balance >= balanceBefore, ActionBalanceFell(asset, balance, balanceBefore));
    return _refundRemainder(asset, balanceBefore, user);
  }
}
