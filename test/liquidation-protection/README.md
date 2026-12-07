# Liquidation Protection: hook and action

Contracts in `src/hooks/liquidation-protection/`, `src/actions/KSLiquidationProtectionAction.sol`,
and the interfaces they use. The hook checks each rescue on the Smart Intent router; the action
performs the repay, supply, or Repay With Collateral (RWC) call the hook has authorized.

## Commands

Unit tests (mocked Pool, no RPC):

```shell
forge test --no-match-path '*/fork/*' --match-path 'test/liquidation-protection/*'
```

The tests pass on forge 1.5 and on 1.8, the version CI uses. Forge 1.8 runs each top-level call of
a test as its own transaction by default (`isolate = true`), which clears transient
storage between calls. The hook keeps its call record in transient storage, so the few tests that
make the router's calls one by one, and need them in one transaction, set
`/// forge-config: default.isolate = false`.

Fork tests (Base, through the live router and forwarder; needs an RPC endpoint):

```shell
RPC_8453=<base rpc url> forge test --match-path 'test/liquidation-protection/fork/*'
```

Coverage of the new contracts (the `--ir-minimum` flag avoids stack-too-deep under coverage):

```shell
RPC_8453=<base rpc url> forge coverage --ir-minimum --match-path 'test/liquidation-protection/*'
```

Anvil (fork of Base at block 65521869, deploys through `script/DeployLiquidationProtection.s.sol`,
grants the action role by impersonating the router admin, then prints the addresses):

```shell
BASE_NODE_URL=<base rpc url> ./script/anvil/liquidation-protection-anvil.sh
```

The anvil script refuses a port that already serves a node, and stops the anvil it started if a
later step fails.

Deploy to a chain: fill `script/config/liquidation-protection.json` for its chain id. The script
requires code at every configured address, and checks the action's and the hook's immutables
(including `RESTORE_TOLERANCE`) against the config and that the hook whitelists the router, before
the admin grants `ACTION_CONTRACT_ROLE`.

## Flow

```mermaid
sequenceDiagram
  participant R as Router
  participant H as Hook
  participant A as Action
  participant P as Aave Pool
  R->>H: beforeExecution (checks, records pending call)
  R->>A: action call, through the forwarder (only the router may call it)
  A->>H: useCall(hash of calldata)
  A->>P: repay / supply (or RWC: flash loan, sell, repay, withdraw)
  A-->>R: RWC returns (repaid, refunded, aTokensTaken)
  R->>H: afterExecution with the action's return data (HF restored, leftovers, sale checks, fire recorded)
```

## Runbook

- The action's `ROUTER`, `POOL`, `HOOK`, `FLASH_ADAPTER`, `MORPHO`, and `SWAP_ROUTER` are
  immutable. A repay or supply pulls from its caller (the router's forwarder, or the router when it
  has none), so a router `updateForwarder` needs no redeploy. A new router means redeploying the
  hook and the action and granting the role on the new one. The hook's `POOL` and
  `RESTORE_TOLERANCE` are immutable too.
- The sale's after-check reads what the action returns, `(repaid, refunded, aTokensTaken)`: the
  debt the Pool repaid, the debt token sent back to the wallet, and the user's aToken balance change
  across the action's own `transferFrom`, less any aToken dust sent back. The cap, the take budget
  and the price floor use these. The hook does not read the user's debt, wallet or aTokens across
  the execution, since the swap route runs code in between and anything it does there is not the
  sale's.
- A sale may not lower the action's own balance of the collateral or the debt token
  (`ActionBalanceFell`), so tokens sent to the action by mistake cannot repay a loan.
- The operator keeps 2 wei of headroom under the cap, the take budget and the user's balance: an
  aToken transfer (aToken revision 5) delivers at least the amount asked but debits the sender and
  the allowance up to 2 wei more, so the measured take can be up to 2 wei above `takeAmount`.
  `takeAmount + 2` must fit under each limit.
- A sale's measured take is what the user's aToken balance lost to the action's transfer, net of
  the aToken dust the action sends back after the withdraw.

## Known gap

No Foundry test runs a sale through the live aggregator (`0x6131B5...`). Fork quotes do not fit a
fixed block, so the fork sale tests use `MockSwapRouter` in a `saleAction` deployed on the fork. The
end-to-end run in `rescue-me-poc/e2e` (Go rescuer, live KyberSwap route on an anvil fork) covers it.
That run sizes the sale from a quote of live Base state while the swap runs on the fork, so the HF
after the sale can land a hair under its restore-to; the contracts do not require reaching it.
