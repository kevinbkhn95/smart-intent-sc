// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {RepayWithCollateralParams} from 'src/interfaces/actions/IKSLiquidationProtectionAction.sol';
import {FLASH_SOURCE_MORPHO_BLUE} from 'src/interfaces/zap/IFlashLoanAdapter.sol';

import {ERC20Mock} from 'openzeppelin-contracts/contracts/mocks/token/ERC20Mock.sol';
import {IERC20} from 'openzeppelin-contracts/contracts/token/ERC20/IERC20.sol';
import {SafeERC20} from 'openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol';

interface IMockFlashReceiver {
  function receiveFlashLoan(
    address[] calldata tokens,
    uint256[] calldata amounts,
    bytes calldata data
  ) external;
}

interface IMockPoolLender {
  function lend(address asset, uint256 amount, address to) external;
}

/// @notice Flash-loan adapter stand-in, settled as the zap FlashLoanAdapter is: the callback gets
/// the pay amount (loan plus the lender's premium) and must send it to the adapter before it
/// returns; the lender then takes it. A Morpho loan is minted and burned back (no premium); an Aave
/// loan comes out of the mock Pool's liquidity and goes back to it with `aavePremiumBps` on top.
contract MockFlashAdapter {
  using SafeERC20 for IERC20;

  uint256 internal constant MORPHO_CONTEXT = FLASH_SOURCE_MORPHO_BLUE << 8;
  uint256 internal constant BPS = 10_000;

  /// @notice Aave v3's flash-loan premium; 5 bps as on Base
  uint256 public aavePremiumBps = 5;
  /// @notice when true, the adapter first calls back with tampered data, as a forged callback would
  bool public forgeCallback;
  /// @notice when true, the adapter returns without lending or calling back
  bool public skipCallback;

  function setAavePremiumBps(uint256 premiumBps) external {
    aavePremiumBps = premiumBps;
  }

  function setForgeCallback(bool isForged) external {
    forgeCallback = isForged;
  }

  function setSkipCallback(bool isSkipped) external {
    skipCallback = isSkipped;
  }

  function flashLoan(uint256 flashLoanContext, bytes calldata lenderParams, bytes calldata data)
    external
  {
    if (skipCallback) return;
    RepayWithCollateralParams memory p = abi.decode(data, (RepayWithCollateralParams));
    address token = p.collateral;
    uint256 amount = p.flashAmount;

    if (flashLoanContext == MORPHO_CONTEXT) {
      ERC20Mock(token).mint(msg.sender, amount);
      _callback(token, amount, data);
      ERC20Mock(token).burn(address(this), amount);
      return;
    }
    (address pool,,) = abi.decode(lenderParams, (address, uint256[], uint256[]));
    uint256 payAmount = amount + amount * aavePremiumBps / BPS;
    IMockPoolLender(pool).lend(token, amount, msg.sender);
    _callback(token, payAmount, data);
    IERC20(token).safeTransfer(pool, payAmount);
  }

  function _callback(address token, uint256 payAmount, bytes calldata data) internal {
    address[] memory tokens = new address[](1);
    tokens[0] = token;
    uint256[] memory amounts = new uint256[](1);
    amounts[0] = payAmount;
    if (forgeCallback) {
      RepayWithCollateralParams memory forged = abi.decode(data, (RepayWithCollateralParams));
      forged.takeAmount += 1;
      IMockFlashReceiver(msg.sender).receiveFlashLoan(tokens, amounts, abi.encode(forged));
    }
    IMockFlashReceiver(msg.sender).receiveFlashLoan(tokens, amounts, data);
  }
}
