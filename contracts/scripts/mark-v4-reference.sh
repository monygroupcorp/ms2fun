#!/usr/bin/env bash
# Mark a V4-priced (kind 2) alignment reference until a convert against it can read, then say so.
#
# A hookless V4 pool keeps no price history, so a kind-2 reference reads a time-weighted price from
# `V4PriceCheckpoint`, which only knows what someone has recorded. Nothing records on a timer: there is
# no keeper. Whoever wants to sweep a vault priced this way runs this first, from their own wallet, and
# pays for the history their convert will read:
#
#   1. it records the pool now, and again every MARK_INTERVAL seconds (240 by default, under the
#      checkpoint's 300-second weight cap so no mark's time is cut off);
#   2. it stops once the checkpoint covers the reference's whole window at full weight — from cold that is
#      the window itself (30 minutes for MS2), about window / MARK_INTERVAL + 1 marks;
#   3. you then call the vault's `convertAndAddLiquidity`. Coverage stays above the read's floor (half the
#      window) for a while after the last mark without another, so there is no race, but do not wait hours.
#
# If the checkpoint already covers the window — someone marked recently — it marks nothing and exits.
# A record weighs nothing in its own block, so marking inside the convert would not help the convert; the
# wait is the price of the history. Skipping this makes the convert revert `CheckpointCoverageTooThin` or
# `CheckpointHistoryTooShort`: the floor fails closed, it never prices from a stale or missing history.
#
# Which reference: TOKEN and REGISTRY (and TARGET_ID when the token is in more than one target), read
# from the registry. Before a reference is pinned — the pin itself refuses until the checkpoint covers
# the window — name it directly instead: CHECKPOINT, POOL_ID and WINDOW.
#
# Usage:
#   RPC_URL=... REGISTRY=0x... TOKEN=0x... scripts/mark-v4-reference.sh <cast send signing flags>
#   RPC_URL=... CHECKPOINT=0x... POOL_ID=0x... WINDOW=1800 scripts/mark-v4-reference.sh --account sweeper
#
# Everything after the script name is passed to `cast send` as-is (`--account`, `--private-key`, ...).
# STATUS_ONLY=1 reads and reports without sending anything. ANVIL_WARP=1 advances a local anvil's clock
# instead of sleeping, for rehearsing this against a fork.
set -euo pipefail

RPC_URL="${RPC_URL:-${ETH_RPC_URL:-}}"
[[ -n "$RPC_URL" ]] || { echo "mark-v4-reference: set RPC_URL" >&2; exit 2; }
MARK_INTERVAL="${MARK_INTERVAL:-240}"
STATUS_ONLY="${STATUS_ONLY:-0}"
ANVIL_WARP="${ANVIL_WARP:-0}"
# The checkpoint's MAX_RECORD_WEIGHT: a mark further apart than this loses the excess.
MAX_RECORD_WEIGHT=300

call() { cast call --rpc-url "$RPC_URL" "$@"; }

if [[ -z "${CHECKPOINT:-}" ]]; then
  [[ -n "${REGISTRY:-}" && -n "${TOKEN:-}" ]] || {
    echo "mark-v4-reference: set REGISTRY and TOKEN, or CHECKPOINT, POOL_ID and WINDOW" >&2
    exit 2
  }
  TARGET_ID="${TARGET_ID:-$(call "$REGISTRY" "tokenToTargetIds(address,uint256)(uint256)" "$TOKEN" 0 | awk '{print $1}')}"
  # (pool, kind, twapWindow)
  ref="$(call "$REGISTRY" "getReferencePool(uint256,address)((address,uint8,uint32))" "$TARGET_ID" "$TOKEN")"
  read -r CHECKPOINT kind WINDOW < <(echo "$ref" | tr -d '(),' | awk '{print $1, $2, $3}')
  if [[ "$CHECKPOINT" == "0x0000000000000000000000000000000000000000" ]]; then
    echo "mark-v4-reference: target $TARGET_ID has no reference pinned for $TOKEN; to mark before the pin, set" \
      "CHECKPOINT, POOL_ID and WINDOW" >&2
    exit 2
  fi
  if [[ "$kind" != "2" ]]; then
    echo "mark-v4-reference: target $TARGET_ID prices $TOKEN by kind $kind, not a V4 checkpoint; nothing to mark" >&2
    exit 2
  fi
  # (poolId, pairToken, pairTargetId)
  POOL_ID="$(call "$REGISTRY" "getV4ReferenceLeg(uint256,address)((bytes32,address,uint256))" "$TARGET_ID" "$TOKEN" \
    | tr -d '(),' | awk '{print $1}')"
fi
[[ -n "${POOL_ID:-}" && -n "${WINDOW:-}" ]] || { echo "mark-v4-reference: set POOL_ID and WINDOW" >&2; exit 2; }
if (( MARK_INTERVAL < 60 || MARK_INTERVAL > MAX_RECORD_WEIGHT )); then
  echo "mark-v4-reference: MARK_INTERVAL must be 60..$MAX_RECORD_WEIGHT (the checkpoint's spacing and weight cap)" >&2
  exit 2
fi

echo "checkpoint $CHECKPOINT, pool $POOL_ID, window ${WINDOW}s, a mark every ${MARK_INTERVAL}s"

# Prints the weight a read over the window would carry now, or nothing when the read reverts.
covered_weight() {
  local out
  out="$(call "$CHECKPOINT" "consult(bytes32,uint32)(int24,uint32)" "$POOL_ID" "$WINDOW" 2>/dev/null)" || return 0
  echo "$out" | sed -n 2p | awk '{print $1}'
}

advance() {
  if [[ "$ANVIL_WARP" == "1" ]]; then
    cast rpc --rpc-url "$RPC_URL" evm_increaseTime "$1" >/dev/null
    cast rpc --rpc-url "$RPC_URL" evm_mine >/dev/null
  else
    sleep "$1"
  fi
}

# From cold, full coverage takes the window plus one mark; allow slack for history already there and
# for a mark that lands a block late.
max_marks=$(( WINDOW / MARK_INTERVAL + 4 ))
marks=0
while :; do
  weight="$(covered_weight)"
  if [[ -n "$weight" ]] && (( weight >= WINDOW )); then
    echo "ready: the checkpoint covers the ${WINDOW}s window at full weight (${weight}s) after $marks mark(s)."
    echo "Convert now. Without another mark a read keeps working for roughly $(( WINDOW / 2 / 60 )) more minutes."
    exit 0
  fi
  if [[ "$STATUS_ONLY" == "1" ]]; then
    echo "not ready: a read over ${WINDOW}s carries ${weight:-no}${weight:+s of} weight; the window needs ${WINDOW}s"
    exit 1
  fi
  if (( marks >= max_marks )); then
    echo "mark-v4-reference: $marks marks and the window is still not covered; check the pool and the clock" >&2
    exit 1
  fi
  cast send --rpc-url "$RPC_URL" "$CHECKPOINT" "record(bytes32)" "$POOL_ID" "$@" >/dev/null
  marks=$(( marks + 1 ))
  echo "mark $marks sent; covered so far: ${weight:-none}${weight:+s}. Next in ${MARK_INTERVAL}s."
  advance "$MARK_INTERVAL"
done
