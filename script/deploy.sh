#!/usr/bin/env bash
# Pronoia deploy runbook: Reactive Lasna (RCs) -> Unichain Sepolia + Base Sepolia (callback
# contracts) -> wiring on Lasna.
#
#   script/deploy.sh [all|preflight|reactive|destination <chain>|wire|extras|platform|fund-rc <eth>|fund-cb <chain> <eth>|addresses]
#
#   extras    Sentinel (approval kill-switch) and Alerts modules on all three chains, then wiring
#   platform  PronoiaRegistry + PronoiaLens + ModelCard on each chain, registering every address
#
# Keys: a Foundry keystore only (`cast wallet import pronoia --interactive`). Every forge call uses
# --account "$ACCOUNT"; the password is read once (hidden prompt) or taken from ETH_PASSWORD if you
# exported it in your shell (a path to a password file, or the password itself). No .env files.
#
# Env (all optional):
#   ACCOUNT=pronoia            keystore name in ~/.foundry/keystores
#   FUND_RC=20                 lREACT (ether units) sent to EACH reactive contract at deploy
#   FUND_CB=0.01               ETH (ether units) sent to EACH callback contract at deploy
#   CRON=Cron10                key in config/cron.json (or "off") used by Wire
#   RPC_LASNA / RPC_UNICHAIN / RPC_BASE   override the foundry.toml rpc aliases
#   FORGE_FLAGS="--legacy"     extra flags appended to every forge script call
#   LASNA_FLAGS                extra flags for Lasna only (default: --with-gas-price 115gwei)
#   FORCE=1                    redeploy even if config/deployments/<chain>.json exists
#   YES=1                      skip the confirmation prompt
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

ACCOUNT=${ACCOUNT:-pronoia}
FUND_RC=${FUND_RC:-20}
FUND_CB=${FUND_CB:-0.01}
CRON=${CRON:-Cron10}
RPC_LASNA=${RPC_LASNA:-lasna}
RPC_UNICHAIN=${RPC_UNICHAIN:-unichain_sepolia}
RPC_BASE=${RPC_BASE:-base_sepolia}
FORGE_FLAGS=${FORGE_FLAGS:-}
# Lasna's RPC rejects txs whose fee exceeds 1 lREACT, and forge prices gas there at ~200 gwei
# (2x the real ~112 gwei). An explicit price keeps large deployments under the cap.
LASNA_FLAGS=${LASNA_FLAGS:---with-gas-price 115gwei --priority-gas-price 1gwei}
DEPLOY_DIR="${DEPLOY_DIR:-$ROOT/config/deployments}"
LASNA_ID=5318007
DEST_CHAINS=(1301 84532)

# ---------------------------------------------------------------- helpers

say() { printf '\033[1;36m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!!\033[0m %s\n' "$*" >&2; }
die() { printf '\033[1;31mxx\033[0m %s\n' "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "missing tool: $1"; }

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

# Resolves the keystore address into $SENDER. Call it in the current shell (not inside $(...))
# so the unlock and the cache survive.
SENDER=""
resolve_sender() {
  unlock
  [[ -n "$SENDER" ]] && return 0
  SENDER="$(cast wallet address --account "$ACCOUNT" --password-file "$PW_FILE")"
}

rpc_of() {
  case "$1" in
    "$LASNA_ID") printf '%s' "$RPC_LASNA" ;;
    1301) printf '%s' "$RPC_UNICHAIN" ;;
    84532) printf '%s' "$RPC_BASE" ;;
    *) die "unknown chain id $1" ;;
  esac
}

chain_id() {
  case "$1" in
    lasna | "$LASNA_ID") echo "$LASNA_ID" ;;
    unichain | unichain_sepolia | 1301) echo 1301 ;;
    base | base_sepolia | 84532) echo 84532 ;;
    *) die "unknown chain '$1' (lasna | unichain | base)" ;;
  esac
}

# forge script <file:contract> <sig> <rpc> [args...]
fscript() {
  local target="$1" sig="$2" rpc="$3"
  shift 3
  resolve_sender
  local extra="$FORGE_FLAGS"
  if [[ "$rpc" == "$RPC_LASNA" ]]; then extra="$extra $LASNA_FLAGS"; fi
  # shellcheck disable=SC2086 # flags are intentionally word-split
  forge script "$target" --sig "$sig" "$@" \
    --rpc-url "$rpc" --account "$ACCOUNT" --password-file "$PW_FILE" \
    --sender "$SENDER" --broadcast --slow $extra
}

wei() { cast to-wei "$1" ether; }
eth() { cast from-wei "$1"; }
balance() { cast balance "$1" --rpc-url "$2"; }

json_get() { jq -r ".$2 // empty" "$DEPLOY_DIR/$1.json" 2>/dev/null || true; }

confirm() {
  [[ "${YES:-0}" == 1 ]] && return 0
  local ans
  read -rp "$1 [y/N] " ans </dev/tty
  [[ "$ans" == y || "$ans" == Y ]] || die "aborted"
}

# ---------------------------------------------------------------- steps

preflight() {
  need forge; need cast; need jq
  say "forge build"
  forge build >/dev/null
  resolve_sender
  local me="$SENDER"
  say "deployer ($ACCOUNT): $me"

  local rc_need cb_need
  rc_need="$(wei "$FUND_RC")"
  cb_need="$(wei "$FUND_CB")"
  rc_need="$(bc <<<"$rc_need * 2")"
  cb_need="$(bc <<<"$cb_need * 2")"
  local ok=1 c rpc bal want
  for c in "$LASNA_ID" "${DEST_CHAINS[@]}"; do
    rpc="$(rpc_of "$c")"
    local got_id
    got_id="$(cast chain-id --rpc-url "$rpc")" || die "rpc $rpc unreachable"
    [[ "$got_id" == "$c" ]] || die "rpc $rpc reports chain $got_id, expected $c"
    bal="$(balance "$me" "$rpc")"
    if [[ "$c" == "$LASNA_ID" ]]; then want="$rc_need"; else want="$cb_need"; fi
    printf '    %-8s %-22s balance %s (needs > %s + gas)\n' "$c" "$rpc" "$(eth "$bal")" "$(eth "$want")"
    if [[ "$(bc <<<"$bal <= $want")" == 1 ]]; then
      warn "chain $c: balance too low"
      ok=0
    fi
  done
  [[ "$ok" == 1 ]] || die "fund the deployer first (or lower FUND_RC / FUND_CB)"
}

guard_existing() {
  local f="$DEPLOY_DIR/$1.json"
  if [[ -f "$f" && "${FORCE:-0}" != 1 ]]; then
    die "$f exists (already deployed). Set FORCE=1 to redeploy (subsequent steps then rebind to the new addresses)."
  fi
}

deploy_reactive() {
  guard_existing "$LASNA_ID"
  say "DeployReactive on Lasna, $FUND_RC lREACT to each RC"
  local amt
  amt="$(wei "$FUND_RC")"
  fscript script/DeployReactive.s.sol:DeployReactive "run(uint256)" "$RPC_LASNA" "$amt"
  say "reflex RC: $(json_get "$LASNA_ID" reflex)"
  say "orders RC: $(json_get "$LASNA_ID" orders)"
}

deploy_destination() {
  local c="$1"
  [[ -f "$DEPLOY_DIR/$LASNA_ID.json" ]] || die "deploy the reactive contracts first (step 'reactive')"
  guard_existing "$c"
  say "DeployDestination on $c, $FUND_CB ETH to executor, hub and oracle"
  local amt rpc
  amt="$(wei "$FUND_CB")"
  rpc="$(rpc_of "$c")"
  fscript script/DeployDestination.s.sol:DeployDestination "run(uint256)" "$rpc" "$amt"
}

cron_topic_dec() {
  if [[ "$1" == off || "$1" == 0 ]]; then
    echo 0
    return
  fi
  local hex
  hex="$(jq -r --arg k "$1" '.[$k] // empty' config/cron.json)"
  [[ -n "$hex" ]] || die "no cron topic '$1' in config/cron.json"
  cast to-dec "$hex"
}

wire() {
  local c
  for c in "$LASNA_ID" "${DEST_CHAINS[@]}"; do
    [[ -f "$DEPLOY_DIR/$c.json" ]] || die "missing $DEPLOY_DIR/$c.json"
  done
  local topic list
  topic="$(cron_topic_dec "$CRON")"
  list="[$(IFS=,; echo "${DEST_CHAINS[*]}")]"
  say "Wire on Lasna: markets/hubs $list, cron $CRON"
  fscript script/Wire.s.sol:Wire "run(uint256[],uint256)" "$RPC_LASNA" "$list" "$topic"
}

deploy_extras() {
  [[ -f "$DEPLOY_DIR/$LASNA_ID.json" ]] || die "deploy the core first (step 'all')"
  local rc_amt cb_amt c rpc list
  rc_amt="$(wei "$FUND_RC")"
  cb_amt="$(wei "$FUND_CB")"
  list="[$(IFS=,; echo "${DEST_CHAINS[*]}")]"
  say "Sentinel + Alerts reactive contracts on Lasna, $FUND_RC lREACT each"
  fscript script/DeploySentinel.s.sol:DeploySentinel "reactive(uint256)" "$RPC_LASNA" "$rc_amt"
  fscript script/DeployAlerts.s.sol:DeployAlerts "deployReactive(uint256)" "$RPC_LASNA" "$rc_amt"
  for c in "${DEST_CHAINS[@]}"; do
    rpc="$(rpc_of "$c")"
    say "ThreatFeed + GuardedAllowance + AlertBook on $c, $FUND_CB ETH per callback contract"
    fscript script/DeploySentinel.s.sol:DeploySentinel "destination(uint256)" "$rpc" "$cb_amt"
    fscript script/DeployAlerts.s.sol:DeployAlerts "deployBook(uint256)" "$rpc" "$cb_amt"
  done
  say "wire Sentinel and Alerts on Lasna"
  fscript script/DeploySentinel.s.sol:DeploySentinel "wire(uint256[])" "$RPC_LASNA" "$list"
  fscript script/DeployAlerts.s.sol:DeployAlerts "wire()" "$RPC_LASNA"
}

deploy_platform() {
  local c
  for c in "$LASNA_ID" "${DEST_CHAINS[@]}"; do
    say "registry, lens and model card on $c"
    fscript script/DeployPlatform.s.sol:DeployPlatform "run()" "$(rpc_of "$c")"
  done
}

print_addresses() {
  say "deployments"
  local c
  for c in "$LASNA_ID" "${DEST_CHAINS[@]}"; do
    local f
    for f in "$c" "sentinel-$c" "alerts-$c" "platform-$c"; do
      if [[ -f "$DEPLOY_DIR/$f.json" ]]; then
        echo "  [$f]"
        jq -r 'to_entries[] | "    \(.key)\t\(.value)"' "$DEPLOY_DIR/$f.json"
      fi
    done
  done
  echo
  echo "  explorers: https://lasna.reactscan.net  https://sepolia.uniscan.xyz  https://sepolia.basescan.org"
  echo "  health:    script/status.sh"
}

usage() { sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }

# ---------------------------------------------------------------- main

cmd="${1:-all}"
case "$cmd" in
  all)
    preflight
    for c in "$LASNA_ID" "${DEST_CHAINS[@]}"; do guard_existing "$c"; done
    confirm "deploy: 2 x $FUND_RC lREACT on Lasna, 2 x $FUND_CB ETH on each of ${DEST_CHAINS[*]}, cron $CRON. Continue?"
    deploy_reactive
    for c in "${DEST_CHAINS[@]}"; do deploy_destination "$c"; done
    wire
    print_addresses
    ;;
  preflight) preflight ;;
  reactive) deploy_reactive; print_addresses ;;
  destination)
    [[ $# -ge 2 ]] || usage
    deploy_destination "$(chain_id "$2")"
    print_addresses
    ;;
  wire) wire ;;
  extras) deploy_extras; print_addresses ;;
  platform) deploy_platform; print_addresses ;;
  fund-rc)
    [[ $# -ge 2 ]] || usage
    say "Fund.reactive: $2 lREACT to each RC (settles debt first)"
    amt="$(wei "$2")"
    fscript script/Fund.s.sol:Fund "reactive(uint256)" "$RPC_LASNA" "$amt"
    ;;
  fund-cb)
    [[ $# -ge 3 ]] || usage
    c="$(chain_id "$2")"
    say "Fund.destination on $c: $3 ETH to executor, hub and oracle (settles debt first)"
    amt="$(wei "$3")"
    rpc="$(rpc_of "$c")"
    fscript script/Fund.s.sol:Fund "destination(uint256)" "$rpc" "$amt"
    ;;
  addresses) print_addresses ;;
  -h | --help | help) usage ;;
  *) usage ;;
esac
