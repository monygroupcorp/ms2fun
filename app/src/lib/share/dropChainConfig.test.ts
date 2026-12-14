import { describe, expect, it } from 'vitest'
import { dropChainRegistries } from './dropChainConfig'

describe('dropChainRegistries', () => {
  it('resolves the populated Sepolia deployment', () => {
    const registries = dropChainRegistries(11155111)
    expect(registries).not.toBeNull()
    expect(registries?.masterRegistry).toMatch(/^0x[0-9a-fA-F]{40}$/)
    expect(registries?.queryAggregator).toMatch(/^0x[0-9a-fA-F]{40}$/)
  })

  it('resolves the populated mainnet deployment — the chain the share button links to', () => {
    const registries = dropChainRegistries(1)
    expect(registries).not.toBeNull()
    expect(registries?.masterRegistry).toMatch(/^0x[0-9a-fA-F]{40}$/)
    expect(registries?.queryAggregator).toMatch(/^0x[0-9a-fA-F]{40}$/)
  })

  it('returns null for the all-zero local placeholder — not a deployed chain', () => {
    expect(dropChainRegistries(1337)).toBeNull()
  })

  it('returns null for a chain with no deployment file at all', () => {
    expect(dropChainRegistries(999999)).toBeNull()
  })
})
