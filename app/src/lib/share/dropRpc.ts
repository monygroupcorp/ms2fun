/**
 * Public, key-less RPC endpoints, per chain id — split out of `../rpc.ts` and DEPENDENCY-FREE ON
 * PURPOSE (same split as `lib/metadata/gateways.ts`'s from `uri.ts`).
 *
 * `../rpc.ts` imports `wagmi`/`wagmi/connectors` to prefer the visitor's own connected wallet
 * ahead of this pool, and wraps it in health ranking sized for a long-lived browser tab. The
 * share-card render Function (`functions/[[path]].ts`) is a one-shot edge read with no wallet and
 * no tab to rank across invocations of — it wants only the bare URL list. `../rpc.ts` reads it from
 * here too, so a provider added or dropped is one edit, not two lists that drift silently apart
 * (see `rpc.ts`'s own doc comment for how an entry earns its place: a CORS preflight, a batched
 * POST, and a body that actually carries a result).
 *
 * NO keyed / referrer-restricted endpoints (Alchemy/Infura/dRPC keys) — rejected on
 * centralization grounds, same as the browser transport.
 */

/** Public, key-less RPC pools per chain id. */
export const PUBLIC_RPC_URLS: Record<number, readonly string[]> = {
  // Ethereum mainnet (chain 1).
  1: [
    'https://ethereum-rpc.publicnode.com',
    'https://eth.drpc.org',
    'https://mainnet.gateway.tenderly.co',
    'https://0xrpc.io/eth',
  ],
  // Sepolia (chain 11155111) — the showcase testnet. Same discipline as the mainnet pool: public,
  // key-less, multi-provider. Testnet endpoints rate-limit harder than mainnet ones.
  11155111: [
    'https://ethereum-sepolia-rpc.publicnode.com',
    'https://sepolia.gateway.tenderly.co',
    'https://0xrpc.io/sep',
  ],
}
