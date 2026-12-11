/**
 * Hand-written ABI slice for the harvest on a ZAMM liquidity vault (`ZAMMAlignmentVault`), the write
 * `components/vault/VaultHarvestPanel` speaks to. ZAMM has no generated binding (see
 * `benefactorPositionAbi`), so this is how the app addresses it.
 *
 * `harvest(minEthOut)` is permissionless and pays its caller nothing: it crystallizes the vault's LP
 * fee growth into the benefactor accumulator and the protocol/community cuts. Against a cold V4
 * reference it records the pool first (`ReferenceQuote.v4Ready`, same as a sweep) and, if the read
 * still fails, collects and pays the ETH side only, leaving the token side for a later harvest. The
 * panel passes a minimum of 1 and lets the vault's own oracle floor bind (`_floorEthOut`), the same
 * pattern `vaultSweepAbi`'s convert uses.
 */
export const zammHarvestAbi = [
  {
    type: 'function',
    name: 'harvest',
    inputs: [{ name: 'minEthOut', type: 'uint256' }],
    outputs: [{ name: 'feesCollected', type: 'uint256' }],
    stateMutability: 'nonpayable',
  },
] as const
