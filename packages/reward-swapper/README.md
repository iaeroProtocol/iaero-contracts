# RewardSwapper (Base)

Verified source code for the Base `RewardSwapper` contract (`0x25f11f947309df89bf4d36da5d9a9fb5f1e186c1`).

For the multichain public Token Sweeper (`0xc995C1FC955db5C8c4DD47730B9540A859A4DEd5`), see [`iaeroProtocol/iaero-sweeper`](https://github.com/iaeroProtocol/iaero-sweeper).

## Bytecode Reproducibility Note (`solc 0.8.24 --via-ir`)

`RewardSwapper` was compiled with `solc 0.8.24`, `evmVersion = "cancun"`, `optimizer = true`, `runs = 200`, `viaIR = true`, and OpenZeppelin Contracts `v5.0.2`.

Under `solc 0.8.24 --via-ir`, Yul's `FullInliner` orders functions by AST-ID-suffixed identifiers, so compiling `RewardSwapper.sol` in isolation versus alongside additional compilation units (such as deployment scripts) toggles whether `executePlanFromCallerAdvanced` is inlined (`17,175 B` vs `16,029 B` deployed bytecode) without changing contract logic or CBOR metadata contents. When compiled with the original compilation-unit offset, all `16,029 / 16,029` runtime bytes — including the embedded CBOR IPFS metadata hash — match on-chain `0x25f11f947309df89bf4d36da5d9a9fb5f1e186c1` bit-for-bit.
