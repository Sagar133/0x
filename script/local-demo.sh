#!/usr/bin/env bash
# Deploys the demo to a local anvil fork of Sepolia and serves the UI against it.
#
#   anvil --fork-url https://ethereum-sepolia-rpc.publicnode.com     # in another terminal
#   ./script/local-demo.sh
#
# Then open http://localhost:8000/?local
set -euo pipefail
cd "$(dirname "$0")/.."

RPC=http://127.0.0.1:8545
# anvil's first dev account: a public test key that anvil unlocks. Local fork only.
DEV=0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266

# On real Sepolia this address has an EIP-7702 delegation (code), which would make Permit2
# check signatures with ERC-1271 instead of ecrecover. Clear it on the fork only.
cast rpc anvil_setCode "$DEV" 0x --rpc-url "$RPC" >/dev/null

# PRIVATE_KEY=0 overrides any key in .env: locally, always sign as the unlocked dev account.
PRIVATE_KEY=0 DEPLOY_OUT=docs/deployments/local.json forge script script/DeploySepolia.s.sol \
  --rpc-url "$RPC" --unlocked --sender "$DEV" --broadcast --start-fresh

echo
echo "UI: http://localhost:8000/?local"
exec python3 -m http.server 8000 --directory docs
