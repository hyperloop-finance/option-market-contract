"""Pin a separate test-only RFQ maker to an existing Chainlink book. No user approvals."""

import argparse
import json
import re
from pathlib import Path

import testnet as tx
from exchange import address
from keeper import CHAINS, ROOT, configure, check


def check_signer(signer, reserved):
    check(
        isinstance(signer, str)
        and re.fullmatch(r"0x[0-9a-f]{40}", signer)
        and signer not in {tx.SIGNER, tx.ZERO, *reserved},
        "Use a dedicated off-chain quote attestor",
    )


def check_runtime(code, template, allowed):
    expected = bytes.fromhex(template["object"][2:])
    received = bytearray.fromhex(code[2:])
    check(len(received) == len(expected))
    links = set()
    for refs in template["immutableReferences"].values():
        fields = set()
        for ref in refs:
            i = ref["start"]
            check(ref["length"] == 32 and i + 32 <= len(expected))
            word = received[i : i + 32]
            check(not any(word[:12]))
            fields.add("0x" + word[-20:].hex())
            received[i : i + 32] = expected[i : i + 32]
        check(len(fields) == 1)
        links.update(fields)
    check(links == allowed and received == expected, "Unexpected quote maker bytecode or links")


def release(chain, signer, broadcast):
    m = configure(chain, broadcast)
    reserved = {m[k] for k in m["runtime"]}
    check_signer(signer, reserved)
    check(
        tx.digest(m["underlying"]) == m["runtime"]["underlying"]
        and tx.digest(m["manager"]) == m["runtime"]["manager"]
    )
    check(
        tx.rpc("eth_getCode", signer, "latest") == "0x", "Use a dedicated unprivileged test signer"
    )
    artifact = json.loads(Path("out/QuoteMaker.sol/QuoteMaker.json").read_bytes())
    payload = artifact["bytecode"]["object"] + m["book"][2:].zfill(64) + signer[2:].zfill(64)
    gas = int(tx.rpc("eth_estimateGas", {"from": tx.SIGNER, "data": payload}), 16)
    check(0 < gas < 6_000_000, "Review creation cost")
    print(f"Testnet {chain} maker estimate {gas} gas, pinned book {m['book']}")
    if not broadcast:
        return
    sha = tx.run("git", "rev-parse", "HEAD")
    check(not Path(f"../deployments/quotes/{chain}.json").exists(), "A public maker already exists")
    label = f"maker-{sha}-{signer}"
    receipt = tx.send(label, None, payload)
    maker = receipt["contractAddress"].lower()
    check(receipt["from"].lower() == tx.SIGNER and maker not in reserved and maker != signer)
    check(address(maker, "book()") == m["book"] and address(maker, "attestor()") == signer)
    code = tx.rpc("eth_getCode", maker, "latest")
    check_runtime(
        code,
        artifact["deployedBytecode"],
        {m[k] for k in ("book", "underlying", "quote", "manager")} | {signer},
    )
    record = dict(
        chainId=chain,
        book=m["book"],
        maker=maker,
        signer=signer,
        runtimeSha256=tx.digest(maker),
        sourceCommit=sha,
        block=int(receipt["blockNumber"], 16),
        transaction=tx.hashes[label],
    )
    (ROOT / f"quotes-{chain}.json").write_text(json.dumps(record, indent=2) + "\n")
    print(json.dumps(record))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--chain", required=True, type=int, choices=CHAINS)
    parser.add_argument("--attestor", required=True)
    parser.add_argument("--broadcast", action="store_true")
    args = parser.parse_args()
    release(args.chain, args.attestor.lower(), args.broadcast)
