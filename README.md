# iAERO Protocol Smart Contracts

Verified, bytecode-reproducible Solidity smart contracts for the **iAERO Protocol** on Base and its six Aero leaf chains (Ethereum, Optimism, Arbitrum, Robinhood, Ink, and Elysium).

- **App:** https://app.iaero.finance
- **Documentation:** https://docs.iaero.finance ([`iaeroProtocol/iaero`](https://github.com/iaeroProtocol/iaero))
- **Multichain Token Sweeper:** [`iaeroProtocol/iaero-sweeper`](https://github.com/iaeroProtocol/iaero-sweeper)
- **Machine-Readable Deployment Manifest:** [`deployments/mainnet.json`](deployments/mainnet.json)

---

## Architecture Overview

```text
User ── AERO or Aero Stake ──► AeroStakeDeposit v2 ──► AeroStakeVault (#1584 + deposited stakes)
 ▲                                    │                         │ votes across 7 Aero chains
 └──────────── iAERO + LIQ ───────────┘                         ▼
                                                          Aero Voter
                                                                │ rewards
                 AeroRewardForwarder v2 (Base) / AeroLeafRewardVault (6 leaf chains)
                                                                ▼
                                                       RewardsHarvesterV2
                     ┌──────────────────────────────────────────┼─────────────────────────┐
                    80%                                        10%                       10%
                     ▼                                          ▼                         ▼
            RewardConverter                           LIQTreasuryRouter (v4)         Peg Reserve
                     │ USDC                            80% │            │ 20%
                     ▼                                     ▼            ▼
  User ──► StakedIAERO (xiAERO) ◄── CompoundingVault  LIQRewardConverterV4   Treasury
                                       (aXiAERO)              │ USDC
                                                              ▼
                                                       LIQStakingUSDC
```

---

## Deployed Contracts

All addresses below are on **Base Mainnet (`8453`)** unless noted otherwise. Every active and legacy contract in this repository is publicly verified on [Sourcify](https://sourcify.dev) (25/25 Base deployments + `AeroLeafRewardVault` across all 6 leaf chains) and matches live on-chain `eth_getCode` runtime bytecode (see [Bytecode Verification](#bytecode-verification)).

### Active Protocol Contracts

| Contract | Role | Address | Package | Compiler |
| --- | --- | --- | --- | --- |
| **iAEROToken** | Liquid staked AERO ERC-20 (`iAERO`) | [`0x81034Fb34009115F215f5d5F564AAc9FfA46a1Dc`](https://basescan.org/address/0x81034Fb34009115F215f5d5F564AAc9FfA46a1Dc) | [`packages/core-and-legacy`](packages/core-and-legacy) | `0.8.24` (`tokens`) |
| **LIQToken** | Protocol governance/bonus token (`LIQ`) | [`0x7ee8964160126081cebC443a42482E95e393e6A8`](https://basescan.org/address/0x7ee8964160126081cebC443a42482E95e393e6A8) | [`packages/core-and-legacy`](packages/core-and-legacy) | `0.8.24` (`tokens`) |
| **LIQLinearVester** | Treasury & team linear LIQ vesting | [`0xF1d25F4ee64988Afad0f1612cc3d540725F319Db`](https://basescan.org/address/0xF1d25F4ee64988Afad0f1612cc3d540725F319Db) | [`packages/core-and-legacy`](packages/core-and-legacy) | `0.8.24` (`vester`) |
| **AeroStakeVault** | Holds permanent Aero stake #1584 & user stakes; enforces Safe voting/claim limits | [`0xA21cA21973681bB68A42B8387E86cA7c144D2de2`](https://basescan.org/address/0xA21cA21973681bB68A42B8387E86cA7c144D2de2) | [`packages/aero-stake-vault`](packages/aero-stake-vault) | `0.8.30` |
| **AeroStakeDeposit v2** | Deposits AERO or Aero stakes; mints iAERO + LIQ | [`0xc9B2D05873a3c49a4142a04a2DCBda81aCC2570D`](https://basescan.org/address/0xc9B2D05873a3c49a4142a04a2DCBda81aCC2570D) | [`packages/aero-stake-deposit`](packages/aero-stake-deposit) | `0.8.30` |
| **AeroRewardForwarder v2** | Claims #1584 Base rewards and forwards to RewardsHarvesterV2 | [`0x5ceEF9c4D123c0D0b52311403A30cE115d973884`](https://basescan.org/address/0x5ceEF9c4D123c0D0b52311403A30cE115d973884) | [`packages/reward-piping`](packages/reward-piping) | `0.8.30` |
| **AeroLeafRewardVault** | Collects #1584 rewards on Ethereum (`1`), Optimism (`10`), Arbitrum (`42161`), Robinhood (`4663`), Ink (`57073`), Elysium (`99901`) | `0xC6bcDf0d212341B4d6fA6Dd94cEed6431E08985B` | [`packages/reward-piping`](packages/reward-piping) | `0.8.30` |
| **RewardsHarvesterV2** | Splits harvested rewards (80% xiAERO / 10% LIQ router / 10% peg reserve) | [`0x77f90d2dDB15Ffe28fa322aDA351d11da3B8bFe5`](https://basescan.org/address/0x77f90d2dDB15Ffe28fa322aDA351d11da3B8bFe5) | [`packages/core-and-legacy`](packages/core-and-legacy) | `0.8.24` |
| **StakedIAERO (`xiAERO`)** | Stake iAERO 1:1 to earn streamed USDC | [`0x44D8172b95a208082327f58c5b42269d48a34847`](https://basescan.org/address/0x44D8172b95a208082327f58c5b42269d48a34847) | [`packages/staking-v2`](packages/staking-v2) | `0.8.24` |
| **CompoundingVault (`aXiAERO`)** | Auto-compounding ERC-20 shares of `xiAERO` | [`0xa00FeB9AA79612f380D523894321F52AD34EB416`](https://basescan.org/address/0xa00FeB9AA79612f380D523894321F52AD34EB416) | [`packages/staking-v2`](packages/staking-v2) | `0.8.24` |
| **RewardConverter** | Oracle-bounded conversion of harvested rewards to USDC for `xiAERO` | [`0xA397Ad9f43967b9AE7Ab54E2dDf61CF8c5585bd8`](https://basescan.org/address/0xA397Ad9f43967b9AE7Ab54E2dDf61CF8c5585bd8) | [`packages/staking-v2`](packages/staking-v2) | `0.8.24` |
| **SwapPolicy (`xiAERO`)** | Timelocked swap route allowlist for `RewardConverter` & `CompoundingVault` | [`0x2F75ae9a734ddDD073E28fDe72E54991E37d28f0`](https://basescan.org/address/0x2F75ae9a734ddDD073E28fDe72E54991E37d28f0) | [`packages/staking-v2`](packages/staking-v2) | `0.8.24` |
| **PairPriceOracle** | `iAERO/USDC` reference oracle (`iAERO/USD ÷ Chainlink USDC/USD`) | [`0x9b801f50AD1fC458146ec69E0010BcDB926E5705`](https://basescan.org/address/0x9b801f50AD1fC458146ec69E0010BcDB926E5705) | [`packages/staking-v2`](packages/staking-v2) | `0.8.24` |
| **AeroIAEROChainlinkFreshTwapFeed** | `iAERO/USD` feed (30-min Aero CL TWAP × Chainlink AERO/USD) | [`0x65B65Def72080EBc82b999D91437f6e083504e23`](https://basescan.org/address/0x65B65Def72080EBc82b999D91437f6e083504e23) | [`packages/staking-v2`](packages/staking-v2) | `0.8.24` |
| **LIQStakingUSDC** | Stake LIQ (7-day lock) to earn streamed USDC | [`0xb72e2d351ad60b97542227ccf58cf9846d1866d1`](https://basescan.org/address/0xb72e2d351ad60b97542227ccf58cf9846d1866d1) | [`packages/liq-staking-v4`](packages/liq-staking-v4) | `0.8.24` |
| **LIQRewardConverterV4** | Converts LIQ stakers' harvest share to USDC and streams to `LIQStakingUSDC` | [`0xa3181187893a54966e0d14ffbae63d7a16edd88a`](https://basescan.org/address/0xa3181187893a54966e0d14ffbae63d7a16edd88a) | [`packages/liq-staking-v4`](packages/liq-staking-v4) | `0.8.24` |
| **LIQTreasuryRouter (v4)** | Splits harvester's 10% protocol share 80% to LIQ stakers / 20% to Treasury | [`0x172e7bf5e0890427bb3bde203f2c6ce143564a4f`](https://basescan.org/address/0x172e7bf5e0890427bb3bde203f2c6ce143564a4f) | [`packages/liq-staking-v4`](packages/liq-staking-v4) | `0.8.24` |
| **LIQ SwapPolicy** | Timelocked swap route allowlist for `LIQRewardConverterV4` | [`0xa25f83b92b85aa3b27e126db4ef3ae12b5814a5c`](https://basescan.org/address/0xa25f83b92b85aa3b27e126db4ef3ae12b5814a5c) | [`packages/liq-staking-v4`](packages/liq-staking-v4) | `0.8.24` |
| **RewardSwapper (Base)** | Multi-route ERC-20 swapper & dust sweeper on Base | [`0x25f11f947309df89bf4d36da5d9a9fb5f1e186c1`](https://basescan.org/address/0x25f11f947309df89bf4d36da5d9a9fb5f1e186c1) | [`packages/reward-swapper`](packages/reward-swapper) | `0.8.24` |

### Legacy & Retired Contracts

Included under [`packages/core-and-legacy/src/legacy`](packages/core-and-legacy/src/legacy) for transparency, withdrawal verification, and audit traceability:

| Contract | Status | Address |
| --- | --- | --- |
| **EpochStakingDistributor** | Active withdrawals (no new rewards since 5 Nov 2026) | [`0x781A80fA817b5a146C440F03EF8643f4aca6588A`](https://basescan.org/address/0x781A80fA817b5a146C440F03EF8643f4aca6588A) |
| **StiAERO (`stiAERO`)** | Active withdrawals (legacy staking receipt) | [`0x72C135B8eEBC57A3823f0920233e1A90FF4D683D`](https://basescan.org/address/0x72C135B8eEBC57A3823f0920233e1A90FF4D683D) |
| **iAEROAutoUSDCVault** | Active withdrawals (final reward week 12 Nov 2026) | [`0xFE5c929677D97723dc822C86c93c7e2D1B59c774`](https://basescan.org/address/0xFE5c929677D97723dc822C86c93c7e2D1B59c774) |
| **LIQStakingDistributorV2** | Active withdrawals (replaced by `LIQStakingUSDC` 12 Nov 2026) | [`0xb81efc6be6622Bf4086566210a6aD134cd0CDdA4`](https://basescan.org/address/0xb81efc6be6622Bf4086566210a6aD134cd0CDdA4) |
| **TreasuryDistributor** | Retired (legacy LIQ router) | [`0xD36b84EeFd1F481a737595C8212c43A9cD76C8e0`](https://basescan.org/address/0xD36b84EeFd1F481a737595C8212c43A9cD76C8e0) |
| **PermalockVault_V5** | Retired (Aerodrome era; paused) | [`0x180DAB53968e599Dd43CF431E27CB01AA5C37909`](https://basescan.org/address/0x180DAB53968e599Dd43CF431E27CB01AA5C37909) |
| **VotingManagerOptimised** | Retired (Aerodrome era) | [`0xA0EBbdeD0E201a9C37F4Bffbb831CB8Db9FEd0B8`](https://basescan.org/address/0xA0EBbdeD0E201a9C37F4Bffbb831CB8Db9FEd0B8) |

---

## Building & Testing

This repository uses modular Foundry packages because live deployments span both Solidity `0.8.30` and `0.8.24` toolchains.

```bash
git clone --recursive https://github.com/iaeroProtocol/iaero-contracts.git
cd iaero-contracts
```

Build and run offline unit, fuzz, and invariant tests for any package:

```bash
cd packages/aero-stake-vault && forge build && forge test
cd packages/aero-stake-deposit && forge build && forge test
cd packages/reward-piping && forge build && forge test
cd packages/staking-v2 && forge build && forge test
cd packages/liq-staking-v4 && forge build && forge test
cd packages/core-and-legacy && forge build && forge test
cd packages/reward-swapper && forge build && forge test
```

## Bytecode Verification

You can independently reproduce and verify that every contract in this repository matches its live deployed Base mainnet runtime bytecode:

```bash
python3 scripts/verify-bytecode.py --rpc-url https://mainnet.base.org
```

## Security & Audits

Public audit reports for protocol contracts are available in [`audits/`](audits/).

- Protocol administration on Base is controlled by the 3-of-4 Protocol Safe (`0x1039CB48254a3150fC604d4B9ea08F66f4739D37`).
- None of the active contracts use upgradeable proxies.
- For security disclosures, see https://docs.iaero.finance.

## License

MIT — see [`LICENSE`](LICENSE).
