#!/usr/bin/env bash
# Starts an anvil fork of Base, deploys the Liquidation Protection hook and action, grants the
# action ACTION_CONTRACT_ROLE through the router admin (impersonated), and prints the addresses.
# anvil keeps running in the background; stop it with: kill <pid printed below>.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_DIR"

BASE_RPC="${BASE_NODE_URL:-https://mainnet.base.org}"
FORK_BLOCK="${FORK_BLOCK:-65521869}"
ANVIL_PORT="${ANVIL_PORT:-8545}"
ANVIL_RPC="http://127.0.0.1:${ANVIL_PORT}"
# anvil's first default account: a public test key, not a secret
DEPLOYER_KEY="${DEPLOYER_KEY:-0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80}"

ROUTER=0xaEE04d31696D14bCe773Db6d1aCEc3398ee09974
GRANT_ROLE_SIG='grantRole(bytes32,address)'
ACTION_CONTRACT_ROLE=$(cast keccak 'ACTION_CONTRACT_ROLE')

# Refuse a port that already answers: deploying onto another node would print its addresses.
if cast chain-id --rpc-url "$ANVIL_RPC" >/dev/null 2>&1; then
  echo "port $ANVIL_PORT is already serving a node; set ANVIL_PORT to a free port" >&2
  exit 1
fi

ANVIL_PID=""
# Stop the anvil this script started if any later step fails; on success it keeps running.
stop_anvil_on_failure() {
  local status=$?
  if [[ $status -ne 0 && -n "$ANVIL_PID" ]]; then
    kill "$ANVIL_PID" 2>/dev/null || true
    echo "setup failed (exit $status); stopped anvil $ANVIL_PID" >&2
  fi
}
trap stop_anvil_on_failure EXIT

anvil --fork-url "$BASE_RPC" --fork-block-number "$FORK_BLOCK" --port "$ANVIL_PORT" \
  --silent >/dev/null 2>&1 &
ANVIL_PID=$!

for _ in $(seq 1 60); do
  if ! kill -0 "$ANVIL_PID" 2>/dev/null; then
    echo "anvil exited before it served on port $ANVIL_PORT" >&2
    exit 1
  fi
  if cast chain-id --rpc-url "$ANVIL_RPC" >/dev/null 2>&1; then break; fi
  sleep 1
done
cast chain-id --rpc-url "$ANVIL_RPC" >/dev/null

ADMIN=$(cast call "$ROUTER" 'defaultAdmin()(address)' --rpc-url "$ANVIL_RPC")
cast rpc anvil_impersonateAccount "$ADMIN" --rpc-url "$ANVIL_RPC" >/dev/null
cast rpc anvil_setBalance "$ADMIN" 0x56BC75E2D63100000 --rpc-url "$ANVIL_RPC" >/dev/null

forge script script/DeployLiquidationProtection.s.sol \
  --rpc-url "$ANVIL_RPC" --private-key "$DEPLOYER_KEY" --broadcast --silent

BROADCAST="$REPO_DIR/broadcast/DeployLiquidationProtection.s.sol/8453/run-latest.json"
HOOK=$(python3 -c "import json,sys;d=json.load(open(sys.argv[1]));print([t['contractAddress'] for t in d['transactions'] if t.get('contractName')=='KSLiquidationProtectionHook'][0])" "$BROADCAST")
ACTION=$(python3 -c "import json,sys;d=json.load(open(sys.argv[1]));print([t['contractAddress'] for t in d['transactions'] if t.get('contractName')=='KSLiquidationProtectionAction'][0])" "$BROADCAST")

cast send "$ROUTER" "$GRANT_ROLE_SIG" "$ACTION_CONTRACT_ROLE" "$ACTION" \
  --from "$ADMIN" --unlocked --rpc-url "$ANVIL_RPC" >/dev/null

echo "anvil pid:      $ANVIL_PID (kill it when done)"
echo "rpc:            $ANVIL_RPC"
echo "router admin:   $ADMIN (impersonated)"
echo "hook:           $HOOK"
echo "action:         $ACTION"
echo "role granted:   ACTION_CONTRACT_ROLE on the action"
