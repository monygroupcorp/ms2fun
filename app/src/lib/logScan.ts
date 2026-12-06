/**
 * Reverse-windowed log scanning (ADR-0010 Tier 1B).
 *
 * A serverless client reads event history straight from the chain. Two rules make that viable on a
 * public RPC:
 *   1. FLOOR at the deploy block, never `0n` — see `deployBlock` / `EXEC404_DEPLOY_BLOCK`.
 *   2. Scan BACKWARD from `latest` in fixed windows, newest-first: `getLogs(latest−W, latest)`, then
 *      `latest−2W…`, down to the floor. Within a window the provider returns logs ascending by
 *      `(block, logIndex)`; walking windows newest-first gives recent activity first, lets feeds
 *      early-stop (`maxWindows`) before reaching the floor, and keeps every request within the
 *      provider's `eth_getLogs` range cap (pick `W ≤` the cap).
 *
 * `reverseWindows` is pure (tested); `scanBackward` drives it over a caller-supplied per-window fetch
 * so it stays generic over event type / abi.
 */
import { activeChainId } from './addresses'
import { FALLBACK_LOG_WINDOW, logWindowForChain } from './logWindow'

/** Default window width (blocks per `getLogs`) on the chain this build talks to: `≤` every pool
 *  endpoint's `eth_getLogs` range cap there (`logWindowForChain`). */
export const DEFAULT_LOG_WINDOW = logWindowForChain(activeChainId)

export interface BlockWindow {
  fromBlock: bigint
  toBlock: bigint
}

/**
 * Inclusive `[floor..latest]` split into newest-first windows of width `≤ size`. Empty when the range
 * is empty (`latest < floor`). Floor is clamped to `>= 0`.
 */
export function reverseWindows(latest: bigint, floor: bigint, size: bigint): BlockWindow[] {
  if (size <= 0n) throw new Error('window size must be > 0')
  const lo = floor < 0n ? 0n : floor
  if (latest < lo) return []

  const windows: BlockWindow[] = []
  let to = latest
  while (true) {
    const from = to - size + 1n > lo ? to - size + 1n : lo
    windows.push({ fromBlock: from, toBlock: to })
    if (from === lo) break
    to = from - 1n
  }
  return windows
}

/**
 * Walk `[floor..latest]` newest-first, calling `fetchWindow(from, to)` per window and concatenating.
 * A window wider than `FALLBACK_LOG_WINDOW` that fails is fetched again in `FALLBACK_LOG_WINDOW`
 * pieces, newest first: the transport's last-resort entries serve only that width, so this is how a
 * scan reaches them when every endpoint serving the full width is down. A piece that fails throws.
 * Stops after `maxWindows` windows if given (feed early-stop), or after the first window that
 * returns anything when `untilFound` is set (a lookup for one log). Results are in window order
 * (newest window first); callers that need strict global order should sort by their own key.
 *
 * `throughQuiet` makes `maxWindows` a cap on a busy room only. A recency feed stops early so a
 * busy channel does not scan its whole history, but a quiet one would stop on nothing and read as
 * empty: a board whose last post is a few windows back showed "be the first" over posts it never
 * reached. With it set, a scan that has found nothing by `maxWindows` keeps walking until the first
 * window that returns anything, or the floor — so an empty result always means an empty range.
 *
 * Read `latest` with `getBlockNumber({ cacheTime: 0 })`. viem otherwise serves the block number from
 * a cache up to a polling interval old, so a scan refetched the moment a write's receipt lands is
 * bounded by the block BEFORE that write and leaves it out — the post, request or bid just sent is
 * missing from the list that was refetched to show it, and nothing refetches again.
 */
export async function scanBackward<T>(
  fetchWindow: (fromBlock: bigint, toBlock: bigint) => Promise<T[]>,
  opts: {
    latest: bigint
    floor: bigint
    window?: bigint
    maxWindows?: number
    untilFound?: boolean
    throughQuiet?: boolean
  },
): Promise<T[]> {
  const windows = reverseWindows(opts.latest, opts.floor, opts.window ?? DEFAULT_LOG_WINDOW)
  const out: T[] = []
  let count = 0
  for (const w of windows) {
    out.push(...(await fetchOrSplit(fetchWindow, w)))
    count += 1
    if (opts.maxWindows !== undefined && count >= opts.maxWindows) {
      if (!opts.throughQuiet || out.length > 0) break
    }
    if (opts.untilFound && out.length > 0) break
  }
  return out
}

async function fetchOrSplit<T>(
  fetchWindow: (fromBlock: bigint, toBlock: bigint) => Promise<T[]>,
  w: BlockWindow,
): Promise<T[]> {
  try {
    return await fetchWindow(w.fromBlock, w.toBlock)
  } catch (error) {
    if (w.toBlock - w.fromBlock + 1n <= FALLBACK_LOG_WINDOW) throw error
    const out: T[] = []
    for (const piece of reverseWindows(w.toBlock, w.fromBlock, FALLBACK_LOG_WINDOW)) {
      out.push(...(await fetchWindow(piece.fromBlock, piece.toBlock)))
    }
    return out
  }
}
