/**
 * @fork — B-27 (data/walk/manifest.json): sweeping a Uniswap V4 liquidity vault's pending ETH into
 * liquidity from `VaultSweepPanel` (`/vault/:address`).
 *
 * CULT's seeded Uni-V4 vault (`UNIv4`, target 2) already carries a warm V4 price reference from the
 * deploy seed's own graduation activity, so the panel reads it as ready rather than warming — the
 * manifest's "reference warm" branch. A wallet credits the vault with pending ETH the app offers no
 * button for (B-21: a plain transfer), then one press of the sweep button converts it: mined,
 * successful, and the pending figure falls by nearly all of it (the LP add's own rounding leaves a
 * dust remainder that rides to the next conversion, so it does not reach exactly zero).
 */
import { parseEther } from 'viem'
import { test, expect, connectWallet, COLLECTOR } from './fixtures/anvilWallet'
import { client, seedVault, sends, testClient } from './fixtures/walk'
import { vaultSweepAbi } from '../src/lib/vaults/vaultSweepAbi'

const vault = seedVault('UNIv4', 2)

test('B-27 · sweep a Uniswap V4 vault into liquidity @fork', async ({ page }) => {
  const snapshot = await testClient.snapshot()
  try {
    // A plain wallet transfer credits the vault's pending ETH — the app offers no button for it
    // (manifest B-21); it is what the sweep below actually converts.
    const pay = await testClient.sendUnsignedTransaction({
      from: COLLECTOR,
      to: vault,
      value: parseEther('0.01'),
    })
    expect(
      (await client.waitForTransactionReceipt({ hash: pay })).status,
      'pending ETH credit',
    ).toBe('success')

    const pendingBefore = await client.readContract({
      address: vault,
      abi: vaultSweepAbi,
      functionName: 'totalPendingETH',
    })
    expect(pendingBefore).toBeGreaterThan(0n)

    await page.goto(`/vault/${vault}`)
    await connectWallet(page)
    await expect(page.getByTestId('vault-sweep-btn')).toBeEnabled({ timeout: 20_000 })
    await sends(page.getByTestId('vault-sweep-btn'))

    // The LP add rounds down what it deploys; the remainder rides to the next conversion rather
    // than vanishing, so the walk is that the press converted most of the ETH, not that it zeroes it.
    const pendingAfter = await client.readContract({
      address: vault,
      abi: vaultSweepAbi,
      functionName: 'totalPendingETH',
    })
    expect(pendingAfter, 'the pending ETH the press converted').toBeLessThan(pendingBefore / 10n)
  } finally {
    await testClient.revert({ id: snapshot })
  }
})
