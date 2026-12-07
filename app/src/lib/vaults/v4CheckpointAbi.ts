/**
 * Hand-written ABI slice for `V4PriceCheckpoint`, the time-weighted price a kind-2 (V4) alignment
 * reference reads. The sweep panel reads it, never writes it: a vault's convert records the pool
 * itself.
 *
 *   - `consult(poolId, window)`: reverts unless a read over `window` works now. The panel treats a
 *     success as "a sweep converts" and any revert as "still warming".
 *   - `Checkpointed`: one per record, so the page can rebuild the recent history and plan the
 *     remaining sweeps (`lib/vaults/v4Warmup`).
 */
export const v4CheckpointAbi = [
  {
    type: 'function',
    name: 'consult',
    inputs: [
      { name: 'poolId', type: 'bytes32' },
      { name: 'window', type: 'uint32' },
    ],
    outputs: [
      { name: 'meanTick', type: 'int24' },
      { name: 'weight', type: 'uint32' },
    ],
    stateMutability: 'view',
  },
  {
    type: 'event',
    name: 'Checkpointed',
    inputs: [
      { name: 'poolId', type: 'bytes32', indexed: true },
      { name: 'tick', type: 'int24', indexed: false },
      { name: 'timestamp', type: 'uint32', indexed: false },
    ],
    anonymous: false,
  },
] as const
