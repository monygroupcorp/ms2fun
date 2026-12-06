/**
 * The four reads a per-drop share card needs, as minimal standalone ABI fragments.
 *
 * Each one mirrors an entry already in `../../generated/contracts.ts` (`masterRegistryV1Abi`'s
 * `resolveName`, `queryAggregatorAbi`'s `getProjectCardsBatch` and `readEdition`) verbatim —
 * copied rather than imported, because the generated file's own first line is
 * `import { ... } from 'wagmi/codegen'`, and the card-render Function
 * (`functions/[[path]].ts`, bundled by Wrangler for a Workers runtime) has no wallet, no React,
 * and no reason to carry wagmi's codegen helpers across that boundary. `getProjectCardsBatch`'s
 * and `readEdition`'s output tuples are copied IN FULL, field-for-field, even though a card reads
 * only a few of them: ABI decoding is positional, so a struct declared with fewer fields than the
 * contract actually returns decodes every field after the gap wrong, not just drops the unused
 * ones.
 *
 * `tokenURI` is not in the generated bindings at all — the DN404 mirror's standard ERC721 view
 * functions never were (see `TokenDetailPage.tsx`, which reads them the same way, "the read idiom
 * from useMessageFeed/useAuctions").
 */

export const resolveNameAbi = [
  {
    type: 'function',
    inputs: [{ name: 'name', internalType: 'string', type: 'string' }],
    name: 'resolveName',
    outputs: [{ name: '', internalType: 'address', type: 'address' }],
    stateMutability: 'view',
  },
] as const

export const getProjectCardsBatchAbi = [
  {
    type: 'function',
    inputs: [{ name: 'instances', internalType: 'address[]', type: 'address[]' }],
    name: 'getProjectCardsBatch',
    outputs: [
      {
        name: 'cards',
        internalType: 'struct QueryAggregator.ProjectCard[]',
        type: 'tuple[]',
        components: [
          { name: 'instance', internalType: 'address', type: 'address' },
          { name: 'name', internalType: 'string', type: 'string' },
          { name: 'metadataURI', internalType: 'string', type: 'string' },
          { name: 'creator', internalType: 'address', type: 'address' },
          { name: 'registeredAt', internalType: 'uint256', type: 'uint256' },
          { name: 'factory', internalType: 'address', type: 'address' },
          { name: 'contractType', internalType: 'string', type: 'string' },
          { name: 'factoryTitle', internalType: 'string', type: 'string' },
          { name: 'vault', internalType: 'address', type: 'address' },
          { name: 'vaultName', internalType: 'string', type: 'string' },
          { name: 'currentPrice', internalType: 'uint256', type: 'uint256' },
          { name: 'totalSupply', internalType: 'uint256', type: 'uint256' },
          { name: 'maxSupply', internalType: 'uint256', type: 'uint256' },
          { name: 'isActive', internalType: 'bool', type: 'bool' },
          { name: 'opensAt', internalType: 'uint256', type: 'uint256' },
          { name: 'extraData', internalType: 'bytes', type: 'bytes' },
          { name: 'featuredRank', internalType: 'uint256', type: 'uint256' },
          { name: 'featuredExpires', internalType: 'uint256', type: 'uint256' },
        ],
      },
    ],
    stateMutability: 'view',
  },
] as const

export const readEditionAbi = [
  {
    type: 'function',
    inputs: [
      { name: 'instance', internalType: 'address', type: 'address' },
      { name: 'editionId', internalType: 'uint256', type: 'uint256' },
    ],
    name: 'readEdition',
    outputs: [
      {
        name: '',
        internalType: 'struct IERC1155EditionReader.Edition',
        type: 'tuple',
        components: [
          { name: 'id', internalType: 'uint256', type: 'uint256' },
          { name: 'pieceTitle', internalType: 'string', type: 'string' },
          { name: 'basePrice', internalType: 'uint256', type: 'uint256' },
          { name: 'supply', internalType: 'uint256', type: 'uint256' },
          { name: 'minted', internalType: 'uint256', type: 'uint256' },
          { name: 'metadataURI', internalType: 'string', type: 'string' },
          {
            name: 'pricingModel',
            internalType: 'enum IERC1155EditionReader.PricingModel',
            type: 'uint8',
          },
          { name: 'priceIncreaseRate', internalType: 'uint256', type: 'uint256' },
          { name: 'openTime', internalType: 'uint256', type: 'uint256' },
        ],
      },
    ],
    stateMutability: 'view',
  },
] as const

/** Standard ERC721 `tokenURI` — the DN404 mirror's read, outside the generated bindings. */
export const tokenUriAbi = [
  {
    type: 'function',
    name: 'tokenURI',
    stateMutability: 'view',
    inputs: [{ name: 'id', type: 'uint256' }],
    outputs: [{ name: '', type: 'string' }],
  },
] as const
