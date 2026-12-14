#!/usr/bin/env bash
# Say whether a V4-priced (kind 2) alignment reference can price a convert now, and if not, why. Sends nothing.
#
# A hookless V4 pool keeps no price history, so a kind-2 reference reads a time-weighted price from
# `V4PriceCheckpoint`, which only knows what someone has recorded. A vault's `convertAndAddLiquidity` records the
# pool itself: against a reference without enough recent history it keeps that record, emits `ReferenceWarming`,
# returns 0 and converts nothing. The sweeper retries; from cold the fourth sweep converts (three five minutes
# apart, then one half an hour after the first). Nothing needs to be run before a sweep. This only reports.
#
# Which reference: TOKEN and REGISTRY (and TARGET_ID when the token is in more than one target), read from the
# registry. Before a reference is pinned, name it directly instead: CHECKPOINT, POOL_ID and WINDOW.
#
# Usage:
#   RPC_URL=... REGISTRY=0x... TOKEN=0x... scripts/v4-reference-status.sh
#   RPC_URL=... CHECKPOINT=0x... POOL_ID=0x... WINDOW=1800 scripts/v4-reference-status.sh
#
# Exits 0 when a read over the window works now, 1 when it does not.
set -euo pipefail

RPC_URL="${RPC_URL:-${ETH_RPC_URL:-}}"
[[ -n "$RPC_URL" ]] || { echo "v4-reference-status: set RPC_URL" >&2; exit 2; }

call() { cast call --rpc-url "$RPC_URL" "$@"; }

if [[ -z "${CHECKPOINT:-}" ]]; then
  [[ -n "${REGISTRY:-}" && -n "${TOKEN:-}" ]] || {
    echo "v4-reference-status: set REGISTRY and TOKEN, or CHECKPOINT, POOL_ID and WINDOW" >&2
    exit 2
  }
  TARGET_ID="${TARGET_ID:-$(call "$REGISTRY" "tokenToTargetIds(address,uint256)(uint256)" "$TOKEN" 0 | awk '{print $1}')}"
  # (pool, kind, twapWindow)
  ref="$(call "$REGISTRY" "getReferencePool(uint256,address)((address,uint8,uint32))" "$TARGET_ID" "$TOKEN")"
  read -r CHECKPOINT kind WINDOW < <(echo "$ref" | tr -d '(),' | awk '{print $1, $2, $3}')
  if [[ "$CHECKPOINT" == "0x0000000000000000000000000000000000000000" ]]; then
    echo "v4-reference-status: target $TARGET_ID has no reference pinned for $TOKEN" >&2
    exit 2
  fi
  if [[ "$kind" != "2" ]]; then
    echo "v4-reference-status: target $TARGET_ID prices $TOKEN by kind $kind, not a V4 checkpoint" >&2
    exit 2
  fi
  # (poolId, pairToken, pairTargetId)
  POOL_ID="$(call "$REGISTRY" "getV4ReferenceLeg(uint256,address)((bytes32,address,uint256))" "$TARGET_ID" "$TOKEN" \
    | tr -d '(),' | awk '{print $1}')"
fi
[[ -n "${POOL_ID:-}" && -n "${WINDOW:-}" ]] || { echo "v4-reference-status: set POOL_ID and WINDOW" >&2; exit 2; }

now="$(cast block latest --field timestamp --rpc-url "$RPC_URL")"
# Five words: the newest record (timestamp, tick, tickWeightCumulative, weightCumulative), then the count.
raw="$(call "$CHECKPOINT" "latest(bytes32)" "$POOL_ID")"
last_ts="$(cast to-dec "0x${raw:2:64}")"
count="$(cast to-dec "0x${raw:258:64}")"
echo "checkpoint $CHECKPOINT, pool $POOL_ID, window ${WINDOW}s"
if [[ "$count" == "0" ]]; then
  echo "records: none"
else
  echo "records: $count kept, the newest $(( now - last_ts ))s ago"
fi

if out="$(call "$CHECKPOINT" "consult(bytes32,uint32)(int24,uint32)" "$POOL_ID" "$WINDOW" 2>&1)"; then
  echo "ready: a read over the window carries $(echo "$out" | sed -n 2p | awk '{print $1}')s of weight. A sweep converts."
  exit 0
fi
case "$out" in
  *0xa77a3b14*) why="no record is a window old yet" ;;
  *0x918be9e1*) why="the newest record a window old is stale: written well before the window opened" ;;
  *0x051d80f5*) why="the records in the window weigh under half of it" ;;
  *) echo "v4-reference-status: the read failed for another reason: $out" >&2; exit 2 ;;
esac
echo "warming: $why."
echo "A sweep records the pool and returns 0. From cold: sweep three times five minutes apart, then again half an"
echo "hour after the first."
exit 1
