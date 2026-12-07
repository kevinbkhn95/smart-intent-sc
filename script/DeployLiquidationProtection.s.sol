// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {KSLiquidationProtectionAction} from 'src/actions/KSLiquidationProtectionAction.sol';
import {
  KSLiquidationProtectionHook
} from 'src/hooks/liquidation-protection/KSLiquidationProtectionHook.sol';

import {Script} from 'forge-std/Script.sol';
import {console} from 'forge-std/console.sol';

/// @title Deploys the Liquidation Protection hook and action for the chain in the config
/// @dev The router's admin must grant ACTION_CONTRACT_ROLE to the action (one transaction). The
///      action pulls from its caller (the router's forwarder), so it takes no forwarder address.
contract DeployLiquidationProtection is Script {
  string internal constant CONFIG_PATH = './script/config/liquidation-protection.json';

  error NoCodeAtAddress(string name, address account);
  error DeploymentMismatch(string field, address expected, address actual);
  error ToleranceMismatch(uint256 expected, uint256 actual);
  error RouterNotWhitelisted(address router);

  struct Config {
    address router;
    address pool;
    address flashLoanAdapter;
    address morpho;
    address swapRouter;
    uint256 restoreTolerance;
  }

  function run()
    external
    returns (KSLiquidationProtectionHook hook, KSLiquidationProtectionAction action)
  {
    Config memory config = _readConfig(block.chainid);
    _requireCode(config);

    vm.startBroadcast();
    address[] memory routers = new address[](1);
    routers[0] = config.router;

    hook = new KSLiquidationProtectionHook(routers, config.pool, config.restoreTolerance);
    action = new KSLiquidationProtectionAction(
      config.pool,
      address(hook),
      config.router,
      config.flashLoanAdapter,
      config.morpho,
      config.swapRouter
    );
    vm.stopBroadcast();

    _checkDeployment(config, hook, action);

    console.log('LiquidationProtectionHook deployed at', address(hook));
    console.log('LiquidationProtectionAction deployed at', address(action));
  }

  /// @dev every address the contracts call or trust must hold code on this chain
  function _requireCode(Config memory config) internal view {
    _requireCodeAt('router', config.router);
    _requireCodeAt('pool', config.pool);
    _requireCodeAt('flashLoanAdapter', config.flashLoanAdapter);
    _requireCodeAt('morpho', config.morpho);
    _requireCodeAt('swapRouter', config.swapRouter);
  }

  function _requireCodeAt(string memory name, address account) internal view {
    if (account.code.length == 0) revert NoCodeAtAddress(name, account);
  }

  /// @dev the action and hook must hold the configured values, and the hook must accept the
  ///      router, before the admin grants the role
  function _checkDeployment(
    Config memory config,
    KSLiquidationProtectionHook hook,
    KSLiquidationProtectionAction action
  ) internal view {
    _checkAddress('hook.POOL', config.pool, hook.POOL());
    if (hook.RESTORE_TOLERANCE() != config.restoreTolerance) {
      revert ToleranceMismatch(config.restoreTolerance, hook.RESTORE_TOLERANCE());
    }
    if (!hook.whitelistedRouters(config.router)) revert RouterNotWhitelisted(config.router);
    _checkAddress('action.HOOK', address(hook), address(action.HOOK()));
    _checkAddress('action.POOL', config.pool, address(action.POOL()));
    _checkAddress('action.ROUTER', config.router, action.ROUTER());
    _checkAddress('action.FLASH_ADAPTER', config.flashLoanAdapter, action.FLASH_ADAPTER());
    _checkAddress('action.MORPHO', config.morpho, action.MORPHO());
    _checkAddress('action.SWAP_ROUTER', config.swapRouter, action.SWAP_ROUTER());
  }

  function _checkAddress(string memory field, address expected, address actual) internal pure {
    if (expected != actual) revert DeploymentMismatch(field, expected, actual);
  }

  function _readConfig(uint256 chainId) internal view returns (Config memory config) {
    string memory json = vm.readFile(CONFIG_PATH);
    string memory prefix = string.concat('.', vm.toString(chainId));
    config.router = vm.parseJsonAddress(json, string.concat(prefix, '.router'));
    config.pool = vm.parseJsonAddress(json, string.concat(prefix, '.pool'));
    config.flashLoanAdapter = vm.parseJsonAddress(json, string.concat(prefix, '.flashLoanAdapter'));
    config.morpho = vm.parseJsonAddress(json, string.concat(prefix, '.morpho'));
    config.swapRouter = vm.parseJsonAddress(json, string.concat(prefix, '.swapRouter'));
    config.restoreTolerance = vm.parseJsonUint(json, string.concat(prefix, '.restoreTolerance'));
  }
}
