// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {ERC20} from 'openzeppelin-contracts/contracts/token/ERC20/ERC20.sol';

/// @notice aToken stand-in: minted and burned only by the mock Pool, transferable like Aave's.
/// `transferFrom` can round like aToken revision 5: the receiver gets the amount asked, while the
/// sender and the allowance lose up to `roundingWei` more, capped at what is left of each.
contract MockAToken is ERC20 {
  error OnlyPool(address caller);

  address public immutable POOL;
  /// @notice the extra wei a `transferFrom` debits from the sender; Aave's worst case is 2
  uint256 public roundingWei;

  constructor(address pool) ERC20('Mock aToken', 'aToken') {
    POOL = pool;
  }

  modifier onlyPool() {
    if (msg.sender != POOL) revert OnlyPool(msg.sender);
    _;
  }

  function mint(address to, uint256 amount) external onlyPool {
    _mint(to, amount);
  }

  function burn(address from, uint256 amount) external onlyPool {
    _burn(from, amount);
  }

  function setRoundingWei(uint256 extraWei) external {
    roundingWei = extraWei;
  }

  function transferFrom(address from, address to, uint256 value) public override returns (bool) {
    uint256 extra = _extraDebit(from, value);
    _spendAllowance(from, msg.sender, value + extra);
    _transfer(from, to, value);
    if (extra != 0) _burn(from, extra);
    return true;
  }

  /// @dev the rounding, capped at the sender's balance and allowance left after `value`
  function _extraDebit(address from, uint256 value) internal view returns (uint256 extra) {
    extra = roundingWei;
    uint256 balance = balanceOf(from);
    uint256 allowed = allowance(from, msg.sender);
    uint256 balanceLeft = balance > value ? balance - value : 0;
    uint256 allowanceLeft = allowed > value ? allowed - value : 0;
    if (extra > balanceLeft) extra = balanceLeft;
    if (extra > allowanceLeft) extra = allowanceLeft;
  }
}
