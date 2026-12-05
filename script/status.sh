#!/usr/bin/env bash
# Pronoia read-only health check (cast call / cast balance only; no keystore, no transactions).
#
#   script/status.sh            Lasna RCs + every deployed destination
#   script/status.sh lasna|unichain|base
#
# Shows: RC balances and system-contract debt, subscriptionCount, paused, Nous regimeOfChain,
#        cron cadence; callback-contract balances and proxy debt, LatencyLedger counts, pool tick.
# Env: RPC_LASNA / RPC_UNICHAIN / RPC_BASE override the foundry.toml rpc aliases.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

RPC_LASNA=${RPC_LASNA:-lasna}
RPC_UNICHAIN=${RPC_UNICHAIN:-unichain_sepolia}
RPC_BASE=${RPC_BASE:-base_sepolia}
DEPLOY_DIR="${DEPLOY_DIR:-$ROOT/config/deployments}"
SYSTEM=0x8888888888888888888888888888888888888888
LASNA_ID=5318007
DESTS=(1301 84532)
LOW_RC_WEI=2000000000000000000 # warn below 2 lREACT
LOW_CB_WEI=2000000000000000    # warn below 0.002 ETH

ISSUES=0
hdr() { printf '\n\033[1;36m== %s\033[0m\n' "$*"; }
row() { printf '  %-26s %s\n' "$1" "$2"; }
flag() { printf '  \033[1;33m!! %s\033[0m\n' "$*"; ISSUES=$((ISSUES + 1)); }

rpc_of() {
  case "$1" in
    "$LASNA_ID") printf '%s' "$RPC_LASNA" ;;
    1301) printf '%s' "$RPC_UNICHAIN" ;;
    84532) printf '%s' "$RPC_BASE" ;;
  esac
}

addr_of() { jq -r ".$2 // empty" "$DEPLOY_DIR/$1.json"; }

# call <rpc> <to> <sig> [args...] -> first token of each output line, or "ERR"
call() {
  local rpc="$1" to="$2" sig="$3"
  shift 3
  cast call "$to" "$sig" "$@" --rpc-url "$rpc" 2>/dev/null | awk '{print $1}' | paste -sd' ' - || true
}
v() { local out; out="$(call "$@")"; printf '%s' "${out:-ERR}"; }

bal() { cast balance "$1" --rpc-url "$2" 2>/dev/null || echo ERR; }
eth() { if [[ "$1" =~ ^[0-9]+$ ]]; then cast from-wei "$1"; else echo "$1"; fi; }
lt() { [[ "$1" =~ ^[0-9]+$ ]] && [[ "$(bc <<<"$1 < $2")" == 1 ]]; }
pos() { [[ "$1" =~ ^[0-9]+$ ]] && [[ "$1" != 0 ]]; }

regime_name() {
  case "$1" in 0) echo "0 CALM" ;; 1) echo "1 VOLATILE" ;; 2) echo "2 TOXIC" ;; *) echo "$1" ;; esac
}

cron_name() {
  local dec="$1" k hex
  [[ "$dec" == 0 ]] && { echo "off"; return; }
  for k in Cron1 Cron10 Cron100 Cron1000 Cron10000; do
    hex="$(jq -r --arg k "$k" '.[$k]' config/cron.json)"
    if [[ "$(cast to-dec "$hex")" == "$dec" ]]; then echo "$k"; return; fi
  done
  echo "$dec"
}

lasna() {
  local f="$DEPLOY_DIR/$LASNA_ID.json" rpc="$RPC_LASNA"
  hdr "Reactive Lasna ($LASNA_ID, rpc $rpc)"
  [[ -f "$f" ]] || { echo "  not deployed ($f missing)"; return; }
  local dep
  dep="$(addr_of "$LASNA_ID" deployer)"
  [[ -n "$dep" ]] && row "deployer $dep" "$(eth "$(bal "$dep" "$rpc")") lREACT"
  local name rc b d
  for name in reflex orders; do
    rc="$(addr_of "$LASNA_ID" "$name")"
    echo "  -- $name RC $rc"
    b="$(bal "$rc" "$rpc")"
    d="$(v "$rpc" "$SYSTEM" "debt(address)(uint256)" "$rc")"
    row "balance" "$(eth "$b") lREACT"
    row "system debt" "$(eth "$d") lREACT"
    row "subscriptionCount" "$(v "$rpc" "$rc" "subscriptionCount()(uint256)")"
    row "paused" "$(v "$rpc" "$rc" "paused()(bool)")"
    lt "$b" "$LOW_RC_WEI" && flag "$name RC balance low: script/deploy.sh fund-rc <lREACT>"
    pos "$d" && flag "$name RC in debt (inactive until covered): script/deploy.sh fund-rc <lREACT>"
    if [[ "$name" == reflex ]]; then
      row "marketCount" "$(v "$rpc" "$rc" "marketCount()(uint256)")"
      row "weightsHash" "$(v "$rpc" "$rc" "weightsHash()(bytes32)")"
      local c
      for c in "${DESTS[@]}"; do
        row "regimeOfChain($c)" "$(regime_name "$(v "$rpc" "$rc" "regimeOfChain(uint256)(uint256)" "$c")")"
      done
    else
      row "hubCount" "$(v "$rpc" "$rc" "hubCount()(uint256)")"
      row "timedCount" "$(v "$rpc" "$rc" "timedCount()(uint256)")"
      local topic
      topic="$(v "$rpc" "$rc" "cronTopic()(uint256)")"
      if [[ "$topic" =~ ^[0-9]+$ ]]; then topic="$(cron_name "$topic")"; fi
      row "cron" "$topic"
      row "cron ticks seen" "$(v "$rpc" "$rc" "ticks()(uint256)")"
    fi
  done
}

dest() {
  local c="$1" f="$DEPLOY_DIR/$1.json" rpc
  rpc="$(rpc_of "$c")"
  hdr "Destination $c (rpc $rpc)"
  [[ -f "$f" ]] || { echo "  not deployed ($f missing)"; return; }
  local proxy pool ledger
  proxy="$(addr_of "$c" proxy)"
  pool="$(addr_of "$c" pool)"
  ledger="$(addr_of "$c" ledger)"
  local dep
  dep="$(addr_of "$LASNA_ID" deployer 2>/dev/null || true)"
  [[ -n "$dep" ]] && row "deployer $dep" "$(eth "$(bal "$dep" "$rpc")") ETH"
  local name cb b d
  for name in executor hub oracle; do
    cb="$(addr_of "$c" "$name")"
    echo "  -- $name $cb"
    b="$(bal "$cb" "$rpc")"
    d="$(v "$rpc" "$proxy" "debt(address)(uint256)" "$cb")"
    row "balance" "$(eth "$b") ETH"
    row "proxy debt" "$(eth "$d") ETH"
    lt "$b" "$LOW_CB_WEI" && flag "$name balance low: script/deploy.sh fund-cb $c <eth>"
    pos "$d" && flag "$name owes the callback proxy (callbacks blocked): script/deploy.sh fund-cb $c <eth>"
  done
  row "executor.triggerCount" "$(v "$rpc" "$(addr_of "$c" executor)" "triggerCount()(uint256)")"
  row "hub.vaultCount" "$(v "$rpc" "$(addr_of "$c" hub)" "vaultCount()(uint256)")"
  local n sum mx avg="-"
  n="$(v "$rpc" "$ledger" "count()(uint256)")"
  sum="$(v "$rpc" "$ledger" "sumLatency()(uint256)")"
  mx="$(v "$rpc" "$ledger" "maxLatency()(uint256)")"
  if pos "$n" && [[ "$sum" =~ ^[0-9]+$ ]]; then avg="$(bc <<<"scale=2; $sum / $n")s"; fi
  row "ledger measurements" "$n (avg $avg, max ${mx}s)"
  row "pool tick / priceX18" "$(v "$rpc" "$pool" "tick()(int24)") / $(eth "$(v "$rpc" "$pool" "priceX18()(uint256)")")"
}

command -v cast >/dev/null || { echo "cast not found" >&2; exit 1; }
command -v jq >/dev/null || { echo "jq not found" >&2; exit 1; }

case "${1:-all}" in
  all) lasna; for c in "${DESTS[@]}"; do dest "$c"; done ;;
  lasna | "$LASNA_ID") lasna ;;
  unichain | unichain_sepolia | 1301) dest 1301 ;;
  base | base_sepolia | 84532) dest 84532 ;;
  *) sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac

echo
if [[ "$ISSUES" == 0 ]]; then echo "status: OK"; else echo "status: $ISSUES issue(s) flagged"; fi
