/**
 * BoardPage — `useGlobalFeed` cache-key isolation regression.
 *
 * Home's activity preview and the board's infinite feed used to share one cache key
 * (`['message-feed', 'global']`) with incompatible shapes: home cached a plain `FeedMessage[]`,
 * the board's `useInfiniteQuery` expects `{ pages, pageParams }`. Whichever query populated the
 * cache first poisoned the other's read — a warm home visit followed by a board mount threw
 * inside tanstack's `getNextPageParam` (`Cannot read properties of undefined (reading 'length')`).
 *
 * This seeds a query client with the home-shaped entry under home's own key and mounts the
 * board's feed hook, asserting it never throws. Before the key split this would have used the
 * same literal key the board reads and reproduced the crash; the fix keeps the two keys distinct
 * so the board never sees home's cache shape.
 */
import { cleanup, renderHook, waitFor } from '@testing-library/react'
import { QueryClient, QueryClientProvider } from '@tanstack/react-query'
import { afterEach, describe, expect, it, vi } from 'vitest'
import type { ReactNode } from 'react'
import { useGlobalFeed } from './BoardPage'
import { homeActivityQueryKey } from '../components/home/useGlobalActivity'
import type { FeedMessage } from '../components/useMessageFeed'
import { FALLBACK_LOG_WINDOW } from '../lib/logWindow'
import { DEFAULT_LOG_WINDOW } from '../lib/logScan'

const mocks = vi.hoisted(() => ({ client: undefined as unknown }))

vi.mock('wagmi', () => ({
  usePublicClient: () => mocks.client,
  useAccount: () => ({ address: undefined }),
}))

vi.mock('../generated/contracts', () => ({
  globalMessageRegistryAbi: [],
  useReadQueryAggregatorGetHomePageData: () => ({ data: undefined }),
}))

afterEach(() => {
  cleanup()
  mocks.client = undefined
})

function wrapper(client: QueryClient) {
  return function Wrapper({ children }: { children: ReactNode }) {
    return <QueryClientProvider client={client}>{children}</QueryClientProvider>
  }
}

const HOME_SHAPED_ENTRY: FeedMessage[] = [
  {
    messageId: 1n,
    instance: '0x0000000000000000000000000000000000000001',
    sender: '0x0000000000000000000000000000000000000002',
    messageType: 0,
    refId: 0n,
    value: 0n,
    content: 'hi',
  },
]

describe('useGlobalFeed / home cache-key isolation', () => {
  it('does not throw when a home-shaped entry is cached under home’s own key', () => {
    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    // The scenario that used to crash: a warm home visit leaves a plain-array entry in the
    // cache before the board ever mounts.
    client.setQueryData(homeActivityQueryKey, HOME_SHAPED_ENTRY)

    const { result } = renderHook(() => useGlobalFeed(), { wrapper: wrapper(client) })

    expect(result.current.hasNextPage).toBe(false)
    expect(result.current.data).toBeUndefined()
  })
})

/**
 * The board feed's second path: when the first page's own window (the chain's full
 * `DEFAULT_LOG_WINDOW`, 50,000 blocks on Sepolia) is refused at that width — as tenderly's
 * `eth_getLogs` is when it's down — `useGlobalFeed` must still load the page, served again in
 * `FALLBACK_LOG_WINDOW` pieces, rather than surfacing the refusal as `isError`.
 */
describe('useGlobalFeed when the page window is refused', () => {
  it('is served again in FALLBACK_LOG_WINDOW pieces, and the page still loads', async () => {
    const deployBlock = 0n
    const latest = deployBlock + DEFAULT_LOG_WINDOW + 5_000n // keeps the floor out of the way
    const fromBlock = latest - DEFAULT_LOG_WINDOW + 1n
    expect(latest - fromBlock + 1n).toBe(DEFAULT_LOG_WINDOW) // the page's own width, unsplit

    const plantedLog = {
      args: {
        messageId: 1n,
        instance: '0x0000000000000000000000000000000000000001',
        sender: '0x0000000000000000000000000000000000000002',
        messageType: 0,
        refId: 0n,
        value: 0n,
        content: 'hi',
      },
      blockNumber: fromBlock, // inside the oldest FALLBACK_LOG_WINDOW piece
    }

    const calls: Array<[bigint, bigint]> = []
    const getContractEvents = vi.fn(
      async ({ fromBlock: from, toBlock: to }: { fromBlock: bigint; toBlock: bigint }) => {
        calls.push([from, to])
        // tenderly down: a window wider than FALLBACK_LOG_WINDOW is refused outright.
        if (to - from + 1n > FALLBACK_LOG_WINDOW) throw new Error('range too wide')
        return plantedLog.blockNumber >= from && plantedLog.blockNumber <= to ? [plantedLog] : []
      },
    )
    mocks.client = { getBlockNumber: async () => latest, getContractEvents }

    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    const { result } = renderHook(() => useGlobalFeed(), { wrapper: wrapper(client) })

    await waitFor(() => expect(result.current.isPending).toBe(false))
    expect(result.current.isError).toBe(false)

    // First attempt is the page's own full-width window; it's refused, so scanBackward re-fetches
    // it in FALLBACK_LOG_WINDOW-wide pieces (5 of them: 50,000 / 10,000).
    expect(calls[0]).toEqual([fromBlock, latest])
    const pieces = calls.slice(1)
    expect(pieces).toHaveLength(5)
    for (const [from, to] of pieces) expect(to - from + 1n).toBeLessThanOrEqual(FALLBACK_LOG_WINDOW)

    expect(result.current.data).toEqual([
      {
        messageId: 1n,
        instance: '0x0000000000000000000000000000000000000001',
        sender: '0x0000000000000000000000000000000000000002',
        messageType: 0,
        refId: 0n,
        value: 0n,
        content: 'hi',
      },
    ])
  })
})

/**
 * A quiet board: the newest window holds no posts, an older one does. A page is one window, so the
 * first page came back empty and the salon read "this wall is empty — be the first" with no way to
 * load older — over a board that had posts. The feed must walk back to them, and must not settle
 * on an empty answer while older history remains unread.
 */
describe('useGlobalFeed on a quiet board', () => {
  it('walks back past empty windows to the newest post, pending until it gets there', async () => {
    const latest = 3n * DEFAULT_LOG_WINDOW + 5_000n
    const oldPost = {
      args: {
        messageId: 7n,
        instance: '0x0000000000000000000000000000000000000001',
        sender: '0x0000000000000000000000000000000000000002',
        messageType: 0,
        refId: 0n,
        value: 0n,
        content: 'still here',
      },
      blockNumber: 1_000n, // three windows below the head
    }
    const getContractEvents = vi.fn(
      async ({ fromBlock: from, toBlock: to }: { fromBlock: bigint; toBlock: bigint }) =>
        oldPost.blockNumber >= from && oldPost.blockNumber <= to ? [oldPost] : [],
    )
    mocks.client = { getBlockNumber: async () => latest, getContractEvents }

    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    const pendingWhileEmpty: boolean[] = []
    const { result } = renderHook(
      () => {
        const feed = useGlobalFeed()
        if (feed.data !== undefined && feed.data.length === 0)
          pendingWhileEmpty.push(feed.isPending)
        return feed
      },
      { wrapper: wrapper(client) },
    )

    await waitFor(() => expect(result.current.data?.map((m) => m.content)).toEqual(['still here']))
    expect(result.current.isPending).toBe(false)
    expect(result.current.isError).toBe(false)
    // Every render that held an empty feed still said "pending", never "empty".
    expect(pendingWhileEmpty.length).toBeGreaterThan(0)
    expect(pendingWhileEmpty.every(Boolean)).toBe(true)
  })
})
