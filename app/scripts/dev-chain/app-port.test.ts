import { describe, expect, it } from 'vitest'
import { resolveE2eAppPort } from './app-port'

describe('resolveE2eAppPort', () => {
  it('keeps :5173 for the default fork', () => {
    expect(resolveE2eAppPort({})).toBe(5173)
    expect(resolveE2eAppPort({ ANVIL_PORT: '', E2E_PORT: '' })).toBe(5173)
    expect(resolveE2eAppPort({ ANVIL_PORT: '8545' })).toBe(5173)
  })

  // Two checkouts on two forks must not land on one server: the port follows the fork.
  it('moves with ANVIL_PORT, so each fork gets its own server', () => {
    expect(resolveE2eAppPort({ ANVIL_PORT: '8611' })).toBe(5239)
    expect(resolveE2eAppPort({ ANVIL_PORT: '8600' })).not.toBe(
      resolveE2eAppPort({ ANVIL_PORT: '8611' }),
    )
  })

  it('takes E2E_PORT over the derived port', () => {
    expect(resolveE2eAppPort({ ANVIL_PORT: '8611', E2E_PORT: '6000' })).toBe(6000)
  })

  it.each(['abc', '0', '65536', ' 6000'])('rejects E2E_PORT %o', (raw) => {
    expect(() => resolveE2eAppPort({ E2E_PORT: raw })).toThrow(/E2E_PORT must be a port number/)
  })

  it('rejects an ANVIL_PORT whose derived port is out of range', () => {
    expect(() => resolveE2eAppPort({ ANVIL_PORT: '100' })).toThrow(/set E2E_PORT/)
  })
})
