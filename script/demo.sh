#!/usr/bin/env bash
# Pronoia demo runbook. Every write goes through `forge script ... --account "$ACCOUNT" --slow --broadcast`.
#
#   script/demo.sh reflex-batch <chain> <n>          n x (arm STOP 5 ticks below, push price 12 ticks down)
#   script/demo.sh take <chain>                      TAKE-profit 15 ticks above, push up through it
#   script/demo.sh hf <chain>                        open a MockLender loan, guard it, crash the price
#   script/demo.sh replay <chain> <from> <to>        replay real v3 flow steps [from, to) (config/replay.json)
#   script/demo.sh trail <chain>                     arm a TRAIL stop (10 ticks, 2 in TOXIC)
#   script/demo.sh bracket <chain>                   OCO stop/take on one escrow, push down
#   script/demo.sh buydip <chain>                    escrow mUSD, buy mETH 40 ticks below
#   script/demo.sh cross <armChain> <watchChain>     STOP on armChain that watches watchChain's pool,
#                                                    then push watchChain's pool through it
#   script/demo.sh fee <chain> <on|off>              NousFeePolicy dynamic fee on the pool
#   script/demo.sh orders-setup <chain> <guardian> <heir1> <heir2> <saver>
#   script/demo.sh paycheck <chain> <vault> <amt>    employer pays <amt> mUSD into vault A (SPLIT)
#   script/demo.sh spend <chain> <vault> <amt> <times>   owner withdrawals (BREAKER)
#   script/demo.sh ping <chain> <vault>              owner proof-of-life (DEADMAN)
#   script/demo.sh orders-extras <chain> <payee>     vault C: RECURRING, REBALANCE, capped DCA
#   script/demo.sh cron <Cron10|Cron100|Cron1000|off>    switch OrdersReactive cron cadence (Lasna)
#   script/demo.sh latency [last]                    read-only: LatencyLedger on both chains
#
# <chain>: unichain | base (or 1301 | 84532). Amounts are in whole tokens (18 decimals), e.g. 1500.
# Env: ACCOUNT=pronoia, ETH_PASSWORD (password file path or the password), RPC_LASNA, RPC_UNICHAIN,
#      RPC_BASE, FORGE_FLAGS (extra forge flags, e.g. "--legacy").
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

ACCOUNT=${ACCOUNT:-pronoia}
RPC_LASNA=${RPC_LASNA:-lasna}
RPC_UNICHAIN=${RPC_UNICHAIN:-unichain_sepolia}
RPC_BASE=${RPC_BASE:-base_sepolia}
FORGE_FLAGS=${FORGE_FLAGS:-}
# Lasna's RPC rejects txs whose fee exceeds 1 lREACT, and forge prices gas there at ~200 gwei
# (2x the real ~112 gwei). An explicit price keeps large deployments under the cap.
LASNA_FLAGS=${LASNA_FLAGS:---with-gas-price 115gwei --priority-gas-price 1gwei}
DEPLOY_DIR="${DEPLOY_DIR:-$ROOT/config/deployments}"
LASNA_ID=5318007

say() { printf '\033[1;36m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31mxx\033[0m %s\n' "$*" >&2; exit 1; }

PW_FILE=""
PW_TMP=""
cleanup() { if [[ -n "$PW_TMP" ]]; then rm -f "$PW_TMP"; fi; }
trap cleanup EXIT INT TERM

# Foundry reads ETH_PASSWORD as a password *file* path. Accept either form, or prompt once.
unlock() {
  [[ -n "$PW_FILE" ]] && return 0
  [[ -f "$HOME/.foundry/keystores/$ACCOUNT" ]] ||
    die "no keystore '$ACCOUNT' in ~/.foundry/keystores (create it: cast wallet import $ACCOUNT --interactive)"
  if [[ -n "${ETH_PASSWORD:-}" && -f "${ETH_PASSWORD}" ]]; then
    PW_FILE="$ETH_PASSWORD"
  else
    local pw
    if [[ -n "${ETH_PASSWORD:-}" ]]; then
      pw="$ETH_PASSWORD"
    else
      [[ -r /dev/tty ]] || die "no TTY for the password prompt; export ETH_PASSWORD"
      read -rsp "keystore password for '$ACCOUNT': " pw </dev/tty
      echo >&2
    fi
    PW_TMP="$(umask 077 && mktemp "${TMPDIR:-/tmp}/pronoia-pw.XXXXXX")"
    printf '%s' "$pw" >"$PW_TMP"
    PW_FILE="$PW_TMP"
  fi
  unset ETH_PASSWORD
}

SENDER=""
resolve_sender() {
  unlock
  [[ -n "$SENDER" ]] && return 0
  SENDER="$(cast wallet address --account "$ACCOUNT" --password-file "$PW_FILE")"
}

chain_id() {
  case "$1" in
    lasna | "$LASNA_ID") echo "$LASNA_ID" ;;
    unichain | unichain_sepolia | 1301) echo 1301 ;;
    base | base_sepolia | 84532) echo 84532 ;;
    *) die "unknown chain '$1' (unichain | base)" ;;
  esac
}

rpc_of() {
  case "$1" in
    "$LASNA_ID") printf '%s' "$RPC_LASNA" ;;
    1301) printf '%s' "$RPC_UNICHAIN" ;;
    84532) printf '%s' "$RPC_BASE" ;;
    *) die "unknown chain id $1" ;;
  esac
}

# Destination chain argument -> chain id; checks that the chain is deployed.
dest() {
  local c
  c="$(chain_id "$1")"
  [[ "$c" != "$LASNA_ID" ]] || die "this subcommand runs on a destination chain (unichain | base)"
  [[ -f "$DEPLOY_DIR/$c.json" ]] || die "chain $c not deployed ($DEPLOY_DIR/$c.json missing); run script/deploy.sh"
  echo "$c"
}

addr_of() { jq -r ".$2 // empty" "$DEPLOY_DIR/$1.json"; }

is_addr() { [[ "$1" =~ ^0x[0-9a-fA-F]{40}$ ]] || die "not an address: $1"; }
is_uint() { [[ "$1" =~ ^[0-9]+$ ]] || die "not a non-negative integer: $1"; }
tokens() { [[ "$1" =~ ^[0-9]+(\.[0-9]+)?$ ]] || die "not an amount: $1"; cast to-wei "$1" ether; }

# fscript <file:contract> <sig> <chainId> [args...]
fscript() {
  local target="$1" sig="$2" c="$3"
  shift 3
  resolve_sender
  say "$target $sig $* on chain $c"
  local extra="$FORGE_FLAGS"
  if [[ "$c" == "$LASNA_ID" || "$c" == lasna ]]; then extra="$extra $LASNA_FLAGS"; fi
  # shellcheck disable=SC2086 # flags are intentionally word-split
  forge script "$target" --sig "$sig" "$@" \
    --rpc-url "$(rpc_of "$c")" --account "$ACCOUNT" --password-file "$PW_FILE" \
    --sender "$SENDER" --slow --broadcast $extra
}

pool_tick() {
  local c="$1"
  cast call "$(addr_of "$c" pool)" "tick()(int24)" --rpc-url "$(rpc_of "$c")"
}

after() {
  local c="$1"
  [[ "${SKIP_AFTER:-0}" == 1 ]] && return 0
  echo "  pool tick now: $(pool_tick "$c")"
  echo "  watch: script/status.sh   |   script/demo.sh latency"
}

latency() {
  local last="${1:-5}" c rpc ledger n sum max i
  is_uint "$last"
  for c in 1301 84532; do
    [[ -f "$DEPLOY_DIR/$c.json" ]] || continue
    rpc="$(rpc_of "$c")"
    ledger="$(addr_of "$c" ledger)"
    n="$(cast call "$ledger" "count()(uint256)" --rpc-url "$rpc" | awk '{print $1}')" ||
      die "chain $c: cannot read ledger $ledger (rpc $rpc)"
    sum="$(cast call "$ledger" "sumLatency()(uint256)" --rpc-url "$rpc" | awk '{print $1}')"
    max="$(cast call "$ledger" "maxLatency()(uint256)" --rpc-url "$rpc" | awk '{print $1}')"
    say "chain $c ledger $ledger"
    if [[ "$n" == 0 ]]; then
      echo "  no measurements yet"
      continue
    fi
    printf '  count %s  avg %ss  max %ss\n' "$n" "$(bc <<<"scale=2; $sum / $n")" "$max"
    printf '  %-8s %-10s %-10s %-8s %s\n' trigger originBlk cbBlk latency originTx
    for ((i = n > last ? n - last : 0; i < n; i++)); do
      # (triggerId, originTx, originBlock, originTs, cbBlock, cbTs)
      local row
      row="$(cast call "$ledger" "measurements(uint256)(uint256,bytes32,uint64,uint64,uint64,uint64)" "$i" --rpc-url "$rpc" | awk '{print $1}' | paste -sd' ' -)"
      read -r tid otx ob ots cbb cbts <<<"$row"
      local lat=0
      if [[ "$ots" != 0 && "$cbts" -ge "$ots" ]]; then lat=$((cbts - ots)); fi
      printf '  %-8s %-10s %-10s %-8s %s\n' "$tid" "$ob" "$cbb" "${lat}s" "$otx"
    done
  done
}

usage() { sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }

# ---------------------------------------------------------------- main

[[ $# -ge 1 ]] || usage
cmd="$1"
shift
case "$cmd" in
  reflex-batch)
    [[ $# -eq 2 ]] || usage
    c="$(dest "$1")"; is_uint "$2"
    fscript script/DemoReflex.s.sol:DemoReflex "batch(uint256)" "$c" "$2"
    after "$c"
    ;;
  take)
    [[ $# -eq 1 ]] || usage
    c="$(dest "$1")"
    fscript script/DemoReflex.s.sol:DemoReflex "take()" "$c"
    after "$c"
    ;;
  hf)
    [[ $# -eq 1 ]] || usage
    c="$(dest "$1")"
    fscript script/DemoReflex.s.sol:DemoReflex "hfGuard()" "$c"
    after "$c"
    ;;
  replay)
    [[ $# -eq 3 ]] || usage
    c="$(dest "$1")"; is_uint "$2"; is_uint "$3"
    steps="$(jq '.steps | length' config/replay.json)"
    ((10#$2 < 10#$3 && 10#$3 <= steps)) || die "need 0 <= from < to <= $steps"
    echo "  expected regimes (0 CALM, 1 VOLATILE, 2 TOXIC): $(jq -r '.expected' config/replay.json)"
    fscript script/Replay.s.sol:Replay "run(uint256,uint256)" "$c" "$2" "$3"
    after "$c"
    ;;
  trail)
    [[ $# -eq 1 ]] || usage
    c="$(dest "$1")"
    fscript script/Replay.s.sol:Replay "trail()" "$c"
    ;;
  bracket)
    [[ $# -eq 1 ]] || usage
    c="$(dest "$1")"
    fscript script/DemoReflex.s.sol:DemoReflex "bracket()" "$c"
    after "$c"
    ;;
  buydip)
    [[ $# -eq 1 ]] || usage
    c="$(dest "$1")"
    fscript script/DemoReflex.s.sol:DemoReflex "buyDip()" "$c"
    after "$c"
    ;;
  cross)
    [[ $# -eq 2 ]] || usage
    a="$(dest "$1")"; w="$(dest "$2")"
    [[ "$a" != "$w" ]] || die "cross: pick two different chains"
    wtick="$(pool_tick "$w")"
    fscript script/DemoReflex.s.sol:DemoReflex "crossArm(uint32,int24)" "$a" "$w" "$((wtick - 20))"
    echo "  waiting 30 s for the reactive side to mirror the trigger"
    sleep 30
    fscript script/DemoReflex.s.sol:DemoReflex "push(int24)" "$w" "$((wtick - 40))"
    after "$a"
    ;;
  fee)
    [[ $# -eq 2 ]] || usage
    c="$(dest "$1")"
    case "$2" in on) on=true ;; off) on=false ;; *) die "fee: on | off" ;; esac
    fscript script/DeployDestination.s.sol:DeployDestination "enableDynamicFee(bool)" "$c" "$on"
    ;;
  orders-extras)
    [[ $# -eq 2 ]] || usage
    c="$(dest "$1")"; is_addr "$2"
    fscript script/DemoOrders.s.sol:DemoOrders "extras(address)" "$c" "$2"
    ;;
  orders-setup)
    [[ $# -eq 5 ]] || usage
    c="$(dest "$1")"
    for a in "$2" "$3" "$4" "$5"; do is_addr "$a"; done
    fscript script/DemoOrders.s.sol:DemoOrders "setup(address,address,address,address)" "$c" "$2" "$3" "$4" "$5"
    echo "  copy 'vault A' / 'vault B' from the logs above for paycheck / spend / ping"
    ;;
  paycheck)
    [[ $# -eq 3 ]] || usage
    c="$(dest "$1")"; is_addr "$2"
    amt="$(tokens "$3")"
    fscript script/DemoOrders.s.sol:DemoOrders "paycheck(address,uint256)" "$c" "$2" "$amt"
    ;;
  spend)
    [[ $# -eq 4 ]] || usage
    c="$(dest "$1")"; is_addr "$2"; is_uint "$4"
    amt="$(tokens "$3")"
    fscript script/DemoOrders.s.sol:DemoOrders "spend(address,uint256,uint256)" "$c" "$2" "$amt" "$4"
    ;;
  ping)
    [[ $# -eq 2 ]] || usage
    c="$(dest "$1")"; is_addr "$2"
    fscript script/DemoOrders.s.sol:DemoOrders "ping(address)" "$c" "$2"
    ;;
  cron)
    [[ $# -eq 1 ]] || usage
    case "$1" in
      Cron10 | Cron100 | Cron1000)
        hex="$(jq -r --arg k "$1" '.[$k]' config/cron.json)"
        topic="$(cast to-dec "$hex")"
        ;;
      off) topic=0 ;;
      *) die "cron: Cron10 | Cron100 | Cron1000 | off" ;;
    esac
    [[ -f "$DEPLOY_DIR/$LASNA_ID.json" ]] || die "reactive contracts not deployed"
    fscript script/Wire.s.sol:Wire "setCron(uint256)" "$LASNA_ID" "$topic"
    ;;
  latency) latency "${1:-5}" ;;
  *) usage ;;
esac
