#!/usr/bin/env python3
"""Verify locally compiled deployedBytecode matches live on-chain runtime bytecode.

Usage:
    python3 scripts/verify-bytecode.py [--rpc-url https://mainnet.base.org]

Requires Foundry (`forge`, `cast`) on PATH. For every contract in
deployments/mainnet.json on Base (chainId 8453), builds the corresponding
package & Foundry profile and compares the compiled deployedBytecode (masking
immutable placeholder offsets and optionally checking CBOR metadata) against
on-chain `eth_getCode`.
"""
import argparse
import glob
import json
import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def strip_cbor(data: bytes) -> bytes:
    if len(data) < 2:
        return data
    cbor_len = int.from_bytes(data[-2:], "big")
    if 2 + cbor_len < len(data) and data[-2 - cbor_len] in (0xA1, 0xA2, 0xA3):
        return data[: -2 - cbor_len]
    return data


def mask_immutables(bytecode: bytes, imm_refs: dict) -> bytearray:
    buf = bytearray(bytecode)
    for refs in (imm_refs or {}).values():
        for ref in refs:
            start = ref["start"]
            length = ref["length"]
            for i in range(start, min(start + length, len(buf))):
                buf[i] = 0
    return buf


def build_package(pkg_dir: Path, profile: str):
    env = os.environ.copy()
    env["FOUNDRY_PROFILE"] = profile
    subprocess.run(
        ["forge", "build", "--force", "--quiet"],
        cwd=pkg_dir,
        env=env,
        check=True,
    )


def get_onchain_code(rpc_url: str, address: str) -> bytes:
    out = subprocess.check_output(
        ["cast", "code", "--rpc-url", rpc_url, address],
        text=True,
    ).strip()
    return bytes.fromhex(out[2:])


def verify_reward_swapper_via_solc(pkg_dir: Path, onchain: bytes) -> tuple[bool, bool]:
    """Verify RewardSwapper accounting for solc 0.8.24 --via-ir AST-ID FullInliner sensitivity."""
    std_raw = subprocess.check_output(
        [
            "forge",
            "verify-contract",
            "0x25f11f947309df89bf4d36da5d9a9fb5f1e186c1",
            "src/contracts/RewardSwapper.sol:RewardSwapper",
            "--show-standard-json-input",
        ],
        cwd=pkg_dir,
        text=True,
    )
    std_in = json.loads(std_raw)
    std_in["settings"]["outputSelection"] = {
        "src/contracts/RewardSwapper.sol": {
            "RewardSwapper": ["evm.deployedBytecode.object"]
        }
    }
    # Locate Foundry's cached solc 0.8.24 binary
    candidates = (
        glob.glob(str(Path.home() / "Library/Application Support/svm/0.8.24/solc*"))
        + glob.glob(str(Path.home() / ".svm/0.8.24/solc*"))
        + glob.glob(str(Path.home() / ".local/share/svm/0.8.24/solc*"))
    )
    if not candidates:
        return False, False
    solc_bin = candidates[0]
    for k in range(5):
        std_in["sources"][f"a_dummy_{k}.sol"] = {
            "content": f"// SPDX-License-Identifier: MIT\npragma solidity 0.8.24;\ncontract D{k} {{ uint256 x; }}\n"
        }
    res = subprocess.run(
        [solc_bin, "--standard-json"],
        input=json.dumps(std_in),
        text=True,
        capture_output=True,
        check=True,
    )
    out = json.loads(res.stdout)
    rt_hex = out["contracts"]["src/contracts/RewardSwapper.sol"]["RewardSwapper"]["evm"][
        "deployedBytecode"
    ]["object"]
    compiled = bytes.fromhex(rt_hex)
    return compiled == onchain, strip_cbor(compiled) == strip_cbor(onchain)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--rpc-url", default="https://mainnet.base.org")
    args = ap.parse_args()

    manifest = json.loads((ROOT / "deployments/mainnet.json").read_text())
    contracts = manifest["contracts"]

    # Group builds by (package, profile) so each profile is compiled cleanly once before reading artifacts
    by_build = {}
    for c in contracts:
        if c.get("chainId") != 8453:
            continue
        key = (c["package"], c.get("profile", "default"))
        by_build.setdefault(key, []).append(c)

    ok_count = 0
    total = 0
    failures = []

    for (pkg, profile), group in by_build.items():
        pkg_dir = ROOT / pkg
        build_package(pkg_dir, profile)

        for c in group:
            total += 1
            onchain = get_onchain_code(args.rpc_url, c["address"])
            if len(onchain) != c["runtimeBytes"]:
                failures.append(f"{c['name']}: on-chain size {len(onchain)} != manifest {c['runtimeBytes']}")
                continue

            if c["name"] == "RewardSwapper":
                exact, code_match = verify_reward_swapper_via_solc(pkg_dir, onchain)
                status = "EXACT (incl. CBOR)" if exact else ("MATCH (code)" if code_match else "MISMATCH")
                print(f"[{'PASS' if code_match else 'FAIL'}] {c['name']:32s} {c['address']}  {len(onchain):6d} B  {status}")
                if code_match:
                    ok_count += 1
                else:
                    failures.append(f"{c['name']}: bytecode mismatch")
                continue

            sol_file = Path(c["source"]).name
            art_path = pkg_dir / "out" / sol_file / f"{c['contractName']}.json"
            art = json.loads(art_path.read_text())
            compiled = bytes.fromhex(art["deployedBytecode"]["object"][2:])
            imm = art["deployedBytecode"].get("immutableReferences", {})

            if len(compiled) != len(onchain):
                failures.append(f"{c['name']}: compiled {len(compiled)} B != on-chain {len(onchain)} B")
                print(f"[FAIL] {c['name']:32s} {c['address']}  compiled={len(compiled)} onchain={len(onchain)}")
                continue

            m_comp = mask_immutables(compiled, imm)
            m_on = mask_immutables(onchain, imm)
            exact_full = bytes(m_comp) == bytes(m_on)
            code_match = bytes(strip_cbor(bytes(m_comp))) == bytes(strip_cbor(bytes(m_on)))
            status = "EXACT (incl. CBOR)" if exact_full else ("MATCH (code)" if code_match else "MISMATCH")
            print(f"[{'PASS' if code_match else 'FAIL'}] {c['name']:32s} {c['address']}  {len(onchain):6d} B  {status}")
            if code_match:
                ok_count += 1
            else:
                failures.append(f"{c['name']}: bytecode mismatch")

    print(f"\nVerified {ok_count}/{total} Base mainnet contracts.")
    if failures:
        print("Failures:")
        for f in failures:
            print("  -", f)
        sys.exit(1)


if __name__ == "__main__":
    main()
