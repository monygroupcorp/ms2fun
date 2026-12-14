/**
 * The two registry addresses a share card needs, per chain — split out of `../addresses.ts` and
 * DEPENDENCY-FREE ON PURPOSE (same reasoning as `lib/metadata/gateways.ts`'s split from `uri.ts`,
 * which this mirrors).
 *
 * `../addresses.ts` reads `import.meta.env.VITE_SEPOLIA_FORK` at module load — a Vite define that
 * exists only because Vite's dev server and build substitute it; nothing guarantees it is defined
 * in the Cloudflare Pages Function (`functions/[[path]].ts`), which Wrangler bundles with its own
 * esbuild, not Vite's. Reading it there risks `Cannot read properties of undefined` before the
 * Function ever answers a request. This file reads neither that flag nor any other environment
 * value — it is the committed deployment files and nothing else — so it carries no such risk.
 *
 * It is also deliberately narrow: `Addresses` (`../addresses.ts`) carries twenty-two contracts: a
 * share card reads two of them, `MasterRegistryV1` (slug -> collection instance) and
 * `QueryAggregator` (instance -> card). The Sepolia-fork dev-channel substitution in
 * `../addresses.ts` is out of scope on purpose too: that flag is "only ever set by hand, in front
 * of `pnpm dev`" (its own doc comment) and never applies to a deployed Function.
 */
import localDeployment from '../../config/local-deployment.json'
import mainnetDeployment from '../../config/mainnet-deployment.json'
import sepoliaDeployment from '../../config/sepolia-deployment.json'

const ZERO_ADDRESS = '0x0000000000000000000000000000000000000000'

export interface DropChainRegistries {
  masterRegistry: `0x${string}`
  queryAggregator: `0x${string}`
}

interface DeploymentFile {
  chainId: number
  contracts: Record<string, string>
}

const DEPLOYMENTS: readonly DeploymentFile[] = [
  localDeployment,
  sepoliaDeployment,
  mainnetDeployment,
]

/**
 * Registries for a chain id, or `null` for a chain this build carries no deployment file for, or
 * whose file is still the committed all-zero placeholder (not deployed yet).
 */
export function dropChainRegistries(chainId: number): DropChainRegistries | null {
  const deployment = DEPLOYMENTS.find((d) => d.chainId === chainId)
  const masterRegistry = deployment?.contracts.MasterRegistryV1
  const queryAggregator = deployment?.contracts.QueryAggregator
  if (masterRegistry === undefined || masterRegistry === ZERO_ADDRESS) return null
  if (queryAggregator === undefined || queryAggregator === ZERO_ADDRESS) return null
  return {
    masterRegistry: masterRegistry as `0x${string}`,
    queryAggregator: queryAggregator as `0x${string}`,
  }
}
