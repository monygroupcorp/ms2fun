/**
 * The recency feeds on a quiet board.
 *
 * Home's preview and a collection's comment feed each read only the most recent few windows, so a
 * board or channel whose last post is older than that came back empty — and the box read "be the
 * first" over posts it had simply not reached. A quiet room is not an empty one: both feeds must
 * walk back to the newest posts when the recent span holds none.
 */
import { cleanup, renderHook, waitFor } from '@testing-library/react'
import { QueryClient, QueryClientProvider } from '@tanstack/react-query'
import { afterEach, describe, expect, it, vi } from 'vitest'
import type { ReactNode } from 'react'
import { DEFAULT_LOG_WINDOW } from '../lib/logScan'
import { useGlobalActivity } from './home/useGlobalActivity'
import { useMessageFeed } from './useMessageFeed'

const mocks = vi.hoisted(() => ({ client: undefined as unknown }))

vi.mock('wagmi', () => ({
  usePublicClient: () => mocks.client,
}))

vi.mock('../generated/contracts', () => ({
  globalMessageRegistryAbi: [],
  useReadGlobalMessageRegistryPostThreshold: () => ({ data: undefined }),
}))

vi.mock('./collection/useInstanceFloor', () => ({
  useInstanceFloor: () => 0n,
}))

afterEach(() => {
  cleanup()
  mocks.client = undefined
})

const CHANNEL = '0x0000000000000000000000000000000000000001' as const

/** A chain whose only post sits ten windows below the head — far past every recency cap. */
function quietChain() {
  const latest = 10n * DEFAULT_LOG_WINDOW + 5_000n
  const post = {
    args: {
      messageId: 3n,
      instance: CHANNEL,
      sender: '0x0000000000000000000000000000000000000002',
      messageType: 0,
      refId: 0n,
      value: 0n,
      content: 'an older word',
    },
    blockNumber: 1_000n,
  }
  mocks.client = {
    getBlockNumber: async () => latest,
    getContractEvents: async ({ fromBlock, toBlock }: { fromBlock: bigint; toBlock: bigint }) =>
      post.blockNumber >= fromBlock && post.blockNumber <= toBlock ? [post] : [],
  }
}

function wrapper({ children }: { children: ReactNode }) {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  return <QueryClientProvider client={client}>{children}</QueryClientProvider>
}

describe('recency feeds on a quiet board', () => {
  it("home's preview reaches the newest post instead of reading empty", async () => {
    quietChain()
    const { result } = renderHook(() => useGlobalActivity(), { wrapper })
    await waitFor(() => expect(result.current.isPending).toBe(false))
    expect(result.current.data?.map((m) => m.content)).toEqual(['an older word'])
  })

  it("a collection's feed reaches the newest post instead of reading empty", async () => {
    quietChain()
    const { result } = renderHook(() => useMessageFeed({ instance: CHANNEL }), { wrapper })
    await waitFor(() => expect(result.current.isPending).toBe(false))
    expect(result.current.data?.map((m) => m.content)).toEqual(['an older word'])
  })
})
