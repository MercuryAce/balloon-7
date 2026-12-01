#!/usr/bin/env bash
# Creates the Balloon Token-2022 mint.
# CLUSTER=localhost is the throwaway rehearsal.
# CLUSTER=mainnet mints the real supply. The Phantom address receives 1,000,000,000.
# Solflare pays the fees and receives 7.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
KEYS="$ROOT/.keys"
mkdir -p "$KEYS"

CLUSTER="${CLUSTER:-localhost}"
case "$CLUSTER" in
  localhost|mainnet) ;;
  *)
    echo "Refusing to run: cluster must be localhost or mainnet (got ${CLUSTER})." >&2
    exit 1
    ;;
esac

TREASURY_AMOUNT=1000000000
OPS_AMOUNT=7
EXPECTED_SUPPLY=1000000007
if (( TREASURY_AMOUNT + OPS_AMOUNT != EXPECTED_SUPPLY )); then
  echo "Recipient amounts must be 1000000000 and 7." >&2
  exit 1
fi

NAME="Balloon"
SYMBOL="BLN7"
DECIMALS=9
SOLFLARE_OPS="7ABYGgS26wJQhSx4NJJjhjy1ZbRSriL6pZxP7oEUUKEi"
PHANTOM_TREASURY="9ywmNjtVnUZEzgxWAUcb3gd7nDmQkpHzbWzpejiqbvm3"
MAINNET_PAYER="${HOME}/Developer/Solana/.keys/bln7-payer.json"
METADATA_URI="https://gateway.irys.xyz/EDUQsznzfjMYtewRqApsQSX7etDcUdXsDGSoWqkovx28"

CONFIG="$KEYS/cli-config.yml"

make_key() {
  local path="$1"
  if [[ ! -f "$path" ]]; then
    solana-keygen new --no-bip39-passphrase --force -o "$path" >/dev/null
  fi
}

if [[ "$CLUSTER" == "localhost" ]]; then
  PAYER="$KEYS/payer.json"
  TREASURY="$KEYS/treasury.json"
  OPS="$KEYS/ops.json"
  URI="https://example.com/token.json"
  make_key "$PAYER"
  make_key "$TREASURY"
  make_key "$OPS"
  treasury_pubkey="$(solana-keygen pubkey "$TREASURY")"
  ops_pubkey="$(solana-keygen pubkey "$OPS")"
  cat >"$CONFIG" <<EOF
---
json_rpc_url: http://127.0.0.1:8899
websocket_url: ws://127.0.0.1:8900
keypair_path: ${PAYER}
commitment: confirmed
EOF
else
  PAYER="$MAINNET_PAYER"
  URI="$METADATA_URI"
  if [[ ! -f "$PAYER" ]]; then
    echo "Mainnet payer keypair is missing: ${PAYER}" >&2
    exit 1
  fi
  payer_pubkey="$(solana-keygen pubkey "$PAYER")"
  treasury_pubkey="$PHANTOM_TREASURY"
  ops_pubkey="$SOLFLARE_OPS"
  if [[ "$payer_pubkey" != "$ops_pubkey" ]]; then
    echo "Mainnet payer ${payer_pubkey} is not the Solflare operations wallet." >&2
    exit 1
  fi
  if [[ "$treasury_pubkey" == "$ops_pubkey" ]]; then
    echo "Treasury and operations must be different wallets." >&2
    exit 1
  fi
  cat >"$CONFIG" <<EOF
---
json_rpc_url: https://api.mainnet-beta.solana.com
websocket_url: wss://api.mainnet-beta.solana.com
keypair_path: ${PAYER}
commitment: confirmed
EOF
fi

if ! solana -C "$CONFIG" cluster-version >/dev/null 2>&1; then
  if [[ "$CLUSTER" == "localhost" ]]; then
    echo "Local validator is not answering on http://127.0.0.1:8899." >&2
    echo "Start one with: solana-test-validator --reset --ledger /tmp/bln7-ledger" >&2
  else
    echo "Mainnet RPC is not answering." >&2
  fi
  exit 1
fi

spl() {
  local cmd="$1"
  shift
  # Flags go after the subcommand. create-account ignores a config path placed
  # before the subcommand and then reports that no fee payer was set.
  # spl-token rejects the mainnet moniker. Pass the RPC URL from the config.
  local rpc
  rpc="$(awk '/^json_rpc_url:/ { print $2; exit }' "$CONFIG")"
  spl-token "$cmd" -C "$CONFIG" -u "$rpc" --program-2022 --fee-payer "$PAYER" "$@"
}

if [[ "$CLUSTER" == "localhost" ]]; then
  echo "Airdropping SOL to the payer."
  solana -C "$CONFIG" airdrop 5 >/dev/null
else
  balance="$(solana -C "$CONFIG" balance | awk '{ print $1; exit }')"
  echo "Mainnet payer ${payer_pubkey} balance: ${balance} SOL"
  echo "Treasury wallet: ${treasury_pubkey}"
  echo "Operations wallet: ${ops_pubkey}"
  awk -v b="$balance" 'BEGIN { if (b + 0 < 0.05) exit 1 }' || {
    echo "Mainnet payer needs at least 0.05 SOL for the mint and token accounts." >&2
    exit 1
  }
fi

echo "Creating the Token-2022 mint on ${CLUSTER}."
create_out="$(spl create-token --decimals "$DECIMALS" --enable-metadata)"
printf '%s\n' "$create_out"
MINT="$(printf '%s\n' "$create_out" | awk '/^Address:/ { print $2; exit }')"
if [[ -z "$MINT" ]]; then
  echo "Could not read the mint address." >&2
  exit 1
fi
printf '%s\n' "$MINT" >"$KEYS/mint-address.txt"

echo "Writing name, symbol, and metadata URI."
spl initialize-metadata "$MINT" "$NAME" "$SYMBOL" "$URI"

echo "Creating recipient token accounts."
treasury_out="$(spl create-account "$MINT" --owner "$treasury_pubkey")"
ops_out="$(spl create-account "$MINT" --owner "$ops_pubkey")"
printf '%s\n' "$treasury_out" "$ops_out"
TREASURY_ACCOUNT="$(printf '%s\n' "$treasury_out" | awk '/Creating account/ { print $3; exit }')"
OPS_ACCOUNT="$(printf '%s\n' "$ops_out" | awk '/Creating account/ { print $3; exit }')"
if [[ -z "$TREASURY_ACCOUNT" || -z "$OPS_ACCOUNT" ]]; then
  echo "Could not read a recipient token account." >&2
  exit 1
fi

echo "Minting ${TREASURY_AMOUNT} to treasury and ${OPS_AMOUNT} to operations."
spl mint "$MINT" "$TREASURY_AMOUNT" "$TREASURY_ACCOUNT"
spl mint "$MINT" "$OPS_AMOUNT" "$OPS_ACCOUNT"

echo "Revoking mint authority."
spl authorize "$MINT" mint --disable

echo "Supply:"
supply_out="$(spl supply "$MINT")"
printf '%s\n' "$supply_out"
supply="$(printf '%s\n' "$supply_out" | awk 'NF { print $1; exit }')"

echo "Display:"
display_out="$(spl display "$MINT")"
printf '%s\n' "$display_out" | tee "$KEYS/display.txt"

fail=0
check() {
  if ! printf '%s\n' "$display_out" | grep -q "$1"; then
    echo "Missing from display: $1" >&2
    fail=1
  fi
}

if [[ "$supply" != "$EXPECTED_SUPPLY" ]]; then
  echo "Supply is ${supply}, expected ${EXPECTED_SUPPLY}." >&2
  fail=1
fi
check "Decimals: ${DECIMALS}"
check "Name: ${NAME}"
check "Symbol: ${SYMBOL}"
check "Mint authority: (not set)"
check "Freeze authority: (not set)"
if [[ "$CLUSTER" == "mainnet" ]]; then
  check "$METADATA_URI"
fi

if (( fail != 0 )); then
  echo "Mint checks failed. Mint: ${MINT}" >&2
  exit 1
fi

if [[ "$CLUSTER" == "localhost" ]]; then
  echo "Local rehearsal passed. Throwaway mint: ${MINT}"
else
  echo "Mainnet mint created: ${MINT}"
  echo "Treasury ${treasury_pubkey} holds ${TREASURY_AMOUNT}."
  echo "Operations ${ops_pubkey} holds ${OPS_AMOUNT}."
  echo "Open Solflare on mainnet and confirm the balloon icon before removing the metadata authority."
fi
