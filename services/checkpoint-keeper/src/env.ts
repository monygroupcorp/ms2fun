import type { ChainEnv } from './chain'

/** The worker's bindings and vars, shared by the cron handler, `/health`, and the `Warmer`. */
export interface Env extends ChainEnv {
  POOL_IDS?: string
  RECORD_AFTER_SECONDS?: string
  MIN_BALANCE_WEI?: string
  MAX_BASE_FEE_WEI?: string
  WARMER?: DurableObjectNamespace
}
