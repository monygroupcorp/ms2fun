/**
 * Both liquidity vault families' per-benefactor surface, as one hand-written ABI slice.
 *
 * UniAlignmentVault and ZAMMAlignmentVault both implement `IAlignmentVault`,
 * so they declare these reads and these writes identically. Neither has a generated
 * binding — the wizard never creates a vault directly, the liquidity module deploys one at
 * graduation and the app finds it through the registry — so a slice is how the app addresses them,
 * and `contract-surface.json`'s `aliases` records which contracts it speaks to.
 *
 * The endowment family is deliberately NOT in that alias list even though it declares the same
 * three writes. It implements all three by reverting `NotSupported`: an endowment has no tradable
 * shares to pay a per-caller claim against and no delegation, and its real payout path is
 * `claimYieldPurse`, which `VaultPanel` already offers. Pointing a claim button at an
 * endowment would be a button that cannot do anything but revert, so the panel this slice feeds
 * renders for the liquidity families only.
 *
 * `getBenefactorContribution` is NOT the whole story for a wallet that contributed since the last
 * conversion. ZAMMAlignmentVault only credits `benefactorContribution` (what that read answers)
 * when a conversion settles a benefactor's share of the dragnet; before that it sits in a separate
 * per-benefactor mapping, `pendingContribution`. UniAlignmentVault names the equivalent mapping
 * `pendingETH` instead and, unlike ZAMM, also credits its settled total (`benefactorTotalETH`,
 * `getBenefactorContribution`'s backing) immediately — but the app cannot tell which family a vault
 * is from the address alone, so both names are probed with `allowFailure`. Each is a real, unrelated
 * function on the OTHER family's contract (ZAMM's own `pendingETH` takes no arguments at all), so
 * only the matching one ever returns success; the other simply fails the read.
 */
export const benefactorPositionAbi = [
  {
    type: 'function',
    name: 'getBenefactorContribution',
    inputs: [{ name: 'benefactor', type: 'address' }],
    outputs: [{ type: 'uint256' }],
    stateMutability: 'view',
  },
  {
    type: 'function',
    name: 'pendingETH',
    inputs: [{ name: 'benefactor', type: 'address' }],
    outputs: [{ type: 'uint256' }],
    stateMutability: 'view',
  },
  {
    type: 'function',
    name: 'pendingContribution',
    inputs: [{ name: 'benefactor', type: 'address' }],
    outputs: [{ type: 'uint256' }],
    stateMutability: 'view',
  },
  {
    type: 'function',
    name: 'getBenefactorShares',
    inputs: [{ name: 'benefactor', type: 'address' }],
    outputs: [{ type: 'uint256' }],
    stateMutability: 'view',
  },
  {
    type: 'function',
    name: 'getBenefactorDelegate',
    inputs: [{ name: 'benefactor', type: 'address' }],
    outputs: [{ type: 'address' }],
    stateMutability: 'view',
  },
  {
    type: 'function',
    name: 'calculateClaimableAmount',
    inputs: [{ name: 'benefactor', type: 'address' }],
    outputs: [{ type: 'uint256' }],
    stateMutability: 'view',
  },
  {
    type: 'function',
    name: 'claimFees',
    inputs: [],
    outputs: [{ type: 'uint256' }],
    stateMutability: 'nonpayable',
  },
  {
    type: 'function',
    name: 'claimFeesAsDelegate',
    inputs: [{ name: 'benefactors', type: 'address[]' }],
    outputs: [{ type: 'uint256' }],
    stateMutability: 'nonpayable',
  },
  {
    type: 'function',
    name: 'delegateBenefactor',
    inputs: [{ name: 'delegate', type: 'address' }],
    outputs: [],
    stateMutability: 'nonpayable',
  },
] as const
