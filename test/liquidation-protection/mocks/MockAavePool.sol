// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {IAavePool} from 'src/interfaces/aave/IAavePool.sol';

import {MockAToken} from './MockAToken.sol';
import {MockAaveOracle, MockAddressesProvider} from './MockAaveOracle.sol';

import {ERC20Mock} from 'openzeppelin-contracts/contracts/mocks/token/ERC20Mock.sol';
import {IERC20} from 'openzeppelin-contracts/contracts/token/ERC20/IERC20.sol';
import {
  IERC20Metadata
} from 'openzeppelin-contracts/contracts/token/ERC20/extensions/IERC20Metadata.sol';

/// @notice Aave Pool stand-in with several reserves. Collateral is the aToken balance per reserve
/// and debt is per reserve, both priced by the mock oracle; HF = collateral * LT / debt in base.
/// @dev Liquidity is the underlying the Pool holds: supplies and setCollateralOf add it, withdraw
///      and lend take it out.
contract MockAavePool is IAavePool {
  error UnknownReserve(address asset);
  error NotEnoughLiquidity(address asset, uint256 requested, uint256 available);

  uint256 public constant LIQUIDATION_THRESHOLD_BPS = 8000;
  uint256 internal constant BPS = 10_000;

  /// @notice the reserve the primary helpers (setCollateral, setDebt, collateralOf, debtOf) use
  address public immutable PRIMARY;
  MockAaveOracle public immutable ORACLE;
  MockAddressesProvider internal immutable PROVIDER;

  address[] internal reserves;
  mapping(address asset => MockAToken aToken) internal aTokens;
  mapping(address asset => mapping(address user => uint256 debt)) internal debts;

  /// @notice when true, repay takes nothing and reports 0
  bool public repayIsNoop;
  /// @notice aTokens a withdraw leaves behind, as Aave's rounding can
  uint256 public withdrawDust;

  constructor(address primaryAsset) {
    PRIMARY = primaryAsset;
    ORACLE = new MockAaveOracle();
    PROVIDER = new MockAddressesProvider(address(ORACLE));
    _addReserve(primaryAsset);
  }

  function addReserve(address asset) external returns (address) {
    return _addReserve(asset);
  }

  function setPrice(address asset, uint256 price) external {
    ORACLE.setPrice(asset, price);
  }

  function setCollateral(address user, uint256 amount) external {
    setCollateralOf(PRIMARY, user, amount);
  }

  /// @notice sets the aToken balance of `user` in `asset`, minting the underlying to the Pool
  function setCollateralOf(address asset, address user, uint256 amount) public {
    MockAToken aToken = _aToken(asset);
    uint256 current = aToken.balanceOf(user);
    if (amount > current) {
      ERC20Mock(asset).mint(address(this), amount - current);
      aToken.mint(user, amount - current);
    } else if (current > amount) {
      aToken.burn(user, current - amount);
    }
  }

  function setDebt(address user, uint256 amount) external {
    setDebtOf(PRIMARY, user, amount);
  }

  function setDebtOf(address asset, address user, uint256 amount) public {
    debts[asset][user] = amount;
  }

  function setRepayIsNoop(bool isNoop) external {
    repayIsNoop = isNoop;
  }

  function setWithdrawDust(uint256 dust) external {
    withdrawDust = dust;
  }

  /// @notice the primary reserve's aToken balance of `user`
  function collateralOf(address user) external view returns (uint256) {
    return aTokens[PRIMARY].balanceOf(user);
  }

  /// @notice the primary reserve's debt of `user`
  function debtOf(address user) external view returns (uint256) {
    return debts[PRIMARY][user];
  }

  function debtOfAsset(address asset, address user) external view returns (uint256) {
    return debts[asset][user];
  }

  /// @inheritdoc IAavePool
  function getUserAccountData(address user)
    external
    view
    returns (uint256, uint256, uint256, uint256, uint256, uint256)
  {
    uint256 collateralBase;
    uint256 debtBase;
    for (uint256 i = 0; i < reserves.length; i++) {
      address asset = reserves[i];
      collateralBase += _baseValue(asset, aTokens[asset].balanceOf(user));
      debtBase += _baseValue(asset, debts[asset][user]);
    }
    uint256 healthFactor = debtBase == 0
      ? type(uint256).max
      : collateralBase * LIQUIDATION_THRESHOLD_BPS * 1e18 / (debtBase * BPS);
    return (collateralBase, debtBase, 0, LIQUIDATION_THRESHOLD_BPS, 0, healthFactor);
  }

  /// @inheritdoc IAavePool
  function repay(address asset, uint256 amount, uint256, address onBehalfOf)
    external
    returns (uint256 paid)
  {
    if (repayIsNoop) return 0;
    uint256 owed = debts[asset][onBehalfOf];
    paid = amount < owed ? amount : owed;
    debts[asset][onBehalfOf] = owed - paid;
    IERC20(asset).transferFrom(msg.sender, address(this), paid);
  }

  /// @inheritdoc IAavePool
  function supply(address asset, uint256 amount, address onBehalfOf, uint16) external {
    IERC20(asset).transferFrom(msg.sender, address(this), amount);
    _aToken(asset).mint(onBehalfOf, amount);
  }

  /// @inheritdoc IAavePool
  function withdraw(address asset, uint256 amount, address to) external returns (uint256) {
    _aToken(asset).burn(msg.sender, amount - withdrawDust);
    _sendLiquidity(asset, amount, to);
    return amount;
  }

  /// @notice Lends `amount` of `asset` to `to`, as an Aave flash loan does
  function lend(address asset, uint256 amount, address to) external {
    _sendLiquidity(asset, amount, to);
  }

  /// @inheritdoc IAavePool
  function getReserveAToken(address asset) external view returns (address) {
    return address(aTokens[asset]);
  }

  /// @inheritdoc IAavePool
  function ADDRESSES_PROVIDER() external view returns (address) {
    return address(PROVIDER);
  }

  function _addReserve(address asset) internal returns (address) {
    MockAToken aToken = new MockAToken(address(this));
    aTokens[asset] = aToken;
    reserves.push(asset);
    return address(aToken);
  }

  function _aToken(address asset) internal view returns (MockAToken aToken) {
    aToken = aTokens[asset];
    if (address(aToken) == address(0)) revert UnknownReserve(asset);
  }

  function _sendLiquidity(address asset, uint256 amount, address to) internal {
    uint256 available = IERC20(asset).balanceOf(address(this));
    if (amount > available) revert NotEnoughLiquidity(asset, amount, available);
    IERC20(asset).transfer(to, amount);
  }

  function _baseValue(address asset, uint256 units) internal view returns (uint256) {
    return units * ORACLE.getAssetPrice(asset) / (10 ** IERC20Metadata(asset).decimals());
  }
}
