# Runtime size, 0.8.28/cancun vs 0.8.38/prague — EIP-170 limit 24,576 B

Every deployed contract's `forge build --sizes` runtime size on this branch's head, compiled once under
`solc-0838-prague`'s own `foundry.toml` (0.8.38, evm_version prague) and once with that file's `solc` and
`evm_version` reverted to main's 0.8.28/cancun — same source, same head, only the compiler config changed,
so the delta is the compiler's effect alone and not the unrelated feature/formatting drift that has since
landed on `main`. `zRouter` and `zQuoter` are existing mainnet addresses, never deployed by this repo, and
are left out.

ERC404BondingOps is the tightest margin in the deployed set both before and after: 921 B before, **886 B**
after, 35 B of this compiler/EVM change against a limit 886 B away. It fits.

| contract | 0.8.28/cancun | 0.8.38/prague | Δ | margin before | margin after |
|---|--:|--:|--:|--:|--:|
| AlignmentEndowmentVault | 10,493 | 10,492 | -1 | 14,083 | 14,084 |
| AlignmentEndowmentVaultFactory | 3,499 | 3,498 | -1 | 21,077 | 21,078 |
| AlignmentHookSwapRouter | 2,988 | 2,987 | -1 | 21,588 | 21,589 |
| AlignmentRegistryV1 | 11,646 | 11,735 | +89 | 12,930 | 12,841 |
| AlignmentTargetRequestRegistry | 7,327 | 7,341 | +14 | 17,249 | 17,235 |
| ComponentRegistry | 3,588 | 3,604 | +16 | 20,988 | 20,972 |
| CurationRegistry | 4,108 | 4,122 | +14 | 20,468 | 20,454 |
| CurveParamsComputer | 3,637 | 3,636 | -1 | 20,939 | 20,940 |
| DeployBondEscrow | 3,743 | 3,742 | -1 | 20,833 | 20,834 |
| DynamicPricingModule | 2,271 | 2,281 | +10 | 22,305 | 22,295 |
| ERC1155Factory | 4,996 | 4,995 | -1 | 19,580 | 19,581 |
| ERC1155Instance | 18,251 | 18,317 | +66 | 6,325 | 6,259 |
| ERC404BondingInstance | 22,306 | 22,376 | +70 | 2,270 | 2,200 |
| **ERC404BondingOps** | 23,655 | 23,690 | +35 | 921 | **886** |
| ERC404Factory | 18,044 | 18,042 | -2 | 6,532 | 6,534 |
| ERC404StakingModule | 5,894 | 5,904 | +10 | 18,682 | 18,672 |
| ERC721AuctionFactory | 19,769 | 19,821 | +52 | 4,807 | 4,755 |
| ERC721AuctionInstance | 13,057 | 13,083 | +26 | 11,519 | 11,493 |
| FeaturedQueueManager | 8,906 | 8,905 | -1 | 15,670 | 15,671 |
| GlobalMessageRegistry | 3,072 | 3,071 | -1 | 21,504 | 21,505 |
| LaunchManager | 1,515 | 1,514 | -1 | 23,061 | 23,062 |
| LiquidityDeployerModule | 13,839 | 13,851 | +12 | 10,737 | 10,725 |
| MasterRegistry (proxy) | 176 | 176 | +0 | 24,400 | 24,400 |
| MasterRegistryV1 | 14,208 | 14,226 | +18 | 10,368 | 10,350 |
| MerkleGatingModule | 4,518 | 4,534 | +16 | 20,058 | 20,042 |
| MetadataOverlayModule | 9,262 | 9,282 | +20 | 15,314 | 15,294 |
| MetadataResolverRouter | 3,978 | 3,994 | +16 | 20,598 | 20,582 |
| ProfileRegistry | 1,593 | 1,606 | +13 | 22,983 | 22,970 |
| ProtocolTreasuryV1 | 2,552 | 2,551 | -1 | 22,024 | 22,025 |
| QueryAggregator | 22,563 | 22,561 | -2 | 2,013 | 2,015 |
| TokenTierBandResolver | 4,063 | 4,085 | +22 | 20,513 | 20,491 |
| UniAlignmentV4Hook | 6,116 | 6,115 | -1 | 18,460 | 18,461 |
| UniAlignmentVault | 17,552 | 17,551 | -1 | 7,024 | 7,025 |
| UniAlignmentVaultFactory | 3,576 | 3,575 | -1 | 21,000 | 21,001 |
| UniTitheHookFactory | 10,022 | 10,020 | -2 | 14,554 | 14,556 |
| UniswapVaultPriceValidator | 6,226 | 6,225 | -1 | 18,350 | 18,351 |
| ZAMMAlignmentVault | 14,013 | 13,983 | -30 | 10,563 | 10,593 |
| ZAMMAlignmentVaultFactory | 3,352 | 3,351 | -1 | 21,224 | 21,225 |
| ZAMMLiquidityDeployerModule | 7,039 | 7,051 | +12 | 17,537 | 17,525 |
| Timelock (Solady) | 3,915 | 3,915 | +0 | 20,661 | 20,661 |

Total across the set: 337,413 B before, 337,893 B after (+480 B). Nothing crosses the 24,576 B limit or the
goal's stated floors (ERC404BondingOps 500 B, ERC404BondingInstance 2,000 B).
