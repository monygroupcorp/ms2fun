/**
 * Hand-written ABI slice for the sweep on a Uniswap V4 liquidity vault (`UniAlignmentVault`), the
 * surface `components/vault/VaultSweepPanel` speaks to. The liquidity vaults have no generated
 * bindings (see `lpVaultAbi`), so this is how the app addresses them.
 *
 *   - `totalPendingETH()`: ETH received and not yet converted into liquidity.
 *   - `alignmentToken()` / `alignmentTargetId()`: which registry reference prices the convert.
 *   - `convertAndAddLiquidity(minOutTarget)`: permissionless. The vault floors `minOutTarget` to its
 *     reference price less its deviation band, so the panel passes 1 and the floor binds; a caller
 *     cannot loosen it. Against a V4 reference too short of history it records the pool, emits
 *     `ReferenceWarming` and returns 0 having converted nothing.
 *
 * The ZAMM family's convert also takes the liquidity add's own minimums, which a page cannot choose
 * for its caller, so it is not addressed here.
 */
export const vaultSweepAbi = [
  {
    type: 'function',
    name: 'totalPendingETH',
    inputs: [],
    outputs: [{ type: 'uint256' }],
    stateMutability: 'view',
  },
  {
    type: 'function',
    name: 'alignmentToken',
    inputs: [],
    outputs: [{ type: 'address' }],
    stateMutability: 'view',
  },
  {
    type: 'function',
    name: 'alignmentTargetId',
    inputs: [],
    outputs: [{ type: 'uint256' }],
    stateMutability: 'view',
  },
  {
    type: 'function',
    name: 'convertAndAddLiquidity',
    inputs: [{ name: 'minOutTarget', type: 'uint256' }],
    outputs: [{ name: 'lpPositionValue', type: 'uint256' }],
    stateMutability: 'nonpayable',
  },
  {
    type: 'event',
    name: 'ReferenceWarming',
    inputs: [
      { name: 'checkpoint', type: 'address', indexed: true },
      { name: 'poolId', type: 'bytes32', indexed: true },
      { name: 'window', type: 'uint32', indexed: false },
    ],
    anonymous: false,
  },
] as const
