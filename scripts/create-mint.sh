#!/usr/bin/env bash
# Phase 2 rehearsal. Creates a throwaway Token-2022 mint on a local validator.
# Devnet and mainnet are later phases. This script refuses any other cluster.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
KEYS="$ROOT/.keys"
mkdir -p "$KEYS"

CLUSTER="${CLUSTER:-localhost}"
if [[ "$CLUSTER" != "localhost" ]]; then
  echo "Refusing to run: this rehearsal only targets localhost (got ${CLUSTER})." >&2
  exit 1
fi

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
# Placeholder until phase 3 uploads metadata.json and the icon.
URI="https://example.com/token.json"

PAYER="$KEYS/payer.json"
TREASURY="$KEYS/treasury.json"
OPS="$KEYS/ops.json"
CONFIG="$KEYS/cli-config.yml"

make_key() {
  local path="$1"
  if [[ ! -f "$path" ]]; then
    solana-keygen new --no-bip39-passphrase --force -o "$path" >/dev/null
  fi
}

make_key "$PAYER"
make_key "$TREASURY"
make_key "$OPS"

cat >"$CONFIG" <<EOF
---
json_rpc_url: http://127.0.0.1:8899
websocket_url: ws://127.0.0.1:8900
keypair_path: ${PAYER}
commitment: confirmed
EOF

if ! solana -C "$CONFIG" cluster-version >/dev/null 2>&1; then
  echo "Local validator is not answering on http://127.0.0.1:8899." >&2
  echo "Start one with: solana-test-validator --reset --ledger /tmp/bln7-ledger" >&2
  exit 1
fi

spl() {
  local cmd="$1"
  shift
  # Flags go after the subcommand. create-account ignores a config path placed
  # before the subcommand and then reports that no fee payer was set.
  spl-token "$cmd" -C "$CONFIG" -u localhost --program-2022 --fee-payer "$PAYER" "$@"
}

echo "Airdropping SOL to the throwaway payer."
solana -C "$CONFIG" airdrop 5 >/dev/null

echo "Creating the Token-2022 mint."
create_out="$(spl create-token --decimals "$DECIMALS" --enable-metadata)"
printf '%s\n' "$create_out"
MINT="$(printf '%s\n' "$create_out" | awk '/^Address:/ { print $2; exit }')"
if [[ -z "$MINT" ]]; then
  echo "Could not read the mint address." >&2
  exit 1
fi
printf '%s\n' "$MINT" >"$KEYS/mint-address.txt"

echo "Writing name, symbol, and placeholder URI."
spl initialize-metadata "$MINT" "$NAME" "$SYMBOL" "$URI"

treasury_pubkey="$(solana-keygen pubkey "$TREASURY")"
ops_pubkey="$(solana-keygen pubkey "$OPS")"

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

if (( fail != 0 )); then
  echo "Rehearsal checks failed. Mint ${MINT} is throwaway either way." >&2
  exit 1
fi

echo "Local rehearsal passed. Throwaway mint: ${MINT}"
