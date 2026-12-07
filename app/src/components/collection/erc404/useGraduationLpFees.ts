/**
 * useGraduationLpFees — the Uni graduation position's LP fees, and the permissionless collect.
 *
 * Graduation liquidity is locked on the liquidity deployer module for good, but the fees the pool
 * charges on it are not: `collectLpFees(instance)` pokes the position and routes what it earned —
 * the ETH side to the instance's active alignment vault, the coin side to the instance's creator.
 * It is permissionless and takes no destination, which is what makes it safe to leave open to anyone.
 *
 * The module records each position it can collect in `graduationLp[instance]`; an instance with no
 * record (not graduated, or graduated on ZAMM, whose module has no LP fee to collect) has nothing to
 * offer, and `collectLpFees` reverts `NoGraduationPosition` for it. The fees owed are not readable
 * without poking the position, so this offers the collect wherever a position exists and lets the
 * receipt say what it moved.
 */
import { zeroAddress } from 'viem'
import {
  liquidityDeployerModuleAbi,
  useReadLiquidityDeployerModuleGraduationLp,
} from '../../../generated/contracts'
import { useTxAction, type TxAction } from '../../ui/useTxAction'
import { useCollectionChainId } from '../useCollectionChain'
import { useGraduatedVenue } from './useGraduatedVenue'

export interface GraduationLpFees {
  /** True once the module confirms it holds a collectable position for this instance. */
  hasPosition: boolean
  /** False until the venue and the position read have both landed. */
  known: boolean
  /** Collect and route the fees. A no-op without a position, so the row need not guard the click. */
  collect: () => void
  tx: TxAction
}

export function useGraduationLpFees(instance: `0x${string}`): GraduationLpFees {
  const chainId = useCollectionChainId()
  const { venue } = useGraduatedVenue(instance)
  const deployer = venue?.kind === 'uniV4' ? venue.deployer : undefined

  const position = useReadLiquidityDeployerModuleGraduationLp({
    ...(deployer ? { address: deployer } : {}),
    chainId,
    args: [instance],
    query: { enabled: deployer !== undefined },
  })

  // The getter returns the GraduationLp struct as a positional tuple `[token, vault]`.
  const token = position.data?.[0]
  const hasPosition = deployer !== undefined && token !== undefined && token !== zeroAddress
  const tx = useTxAction({ instance })

  return {
    hasPosition,
    known: venue !== undefined && (venue.kind !== 'uniV4' || token !== undefined),
    collect: () => {
      if (!deployer || !hasPosition) return
      tx.send({
        address: deployer,
        abi: liquidityDeployerModuleAbi,
        functionName: 'collectLpFees',
        args: [instance],
        chainId,
      })
    },
    tx,
  }
}
