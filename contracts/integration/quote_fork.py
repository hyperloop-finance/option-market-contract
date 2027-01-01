"""Verify two fresh public RFQs on a disposable, loopback-only Anvil fork.

This script cannot sign or submit transactions to a public network. The fork
retains the testnet chain ID because each signed quote commits to that domain.
"""

import argparse
from contextlib import contextmanager
import hashlib
import http.client
import json
from pathlib import Path
import re
import socket
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "script"))
import testnet as tx

RESERVE = "reserve((uint64,uint64,bool,uint64,uint64,uint32,uint80,uint64,uint64,uint64,uint64),bool,uint32,bytes)"
SUBMIT = "submit(((uint64,uint64,bool),uint8,uint64,uint32,uint64,uint256,uint128,address),uint256[],uint8)"


def local_chain(expected, version, actual):
    tx.require(
        expected in (421614, 46630)
        and expected == actual
        and "anvil" in version.lower(),
        "Expected an isolated testnet fork",
    )


def validate(sheet, pin):
    t = sheet["tick"]
    tx.require(
        sheet["venue"] == pin
        and sheet["block"] >= pin["block"]
        and re.fullmatch("0x[0-9a-fA-F]{64}", sheet["hash"])
        and sheet["rows"]
        and 0
        < t["updatedAt"]
        <= t["issuedAt"]
        < t["deadline"]
        <= min(t["issuedAt"] + 120, t["updatedAt"] + 900),
        "Unrecognized or stale surface",
    )
    for q in sheet["rows"]:
        tx.require(
            0 < int(q["bid"]) < int(q["ask"])
            and 0 < q["maxLots"] <= 10
            and q["expiry"] >= t["deadline"] + 600
            and q["expiry"] % 86400 == 28800
            and re.fullmatch("0x[0-9a-fA-F]{130}", q["signature"]),
            "Invalid quote data",
        )


def wings(prior, head):
    a, b = prior["tick"], head["tick"]
    tx.require(
        prior["block"] < head["block"]
        and a["issuedAt"] < b["issuedAt"] < a["deadline"] - 55
        and (a["round"], a["spot"]) == (b["round"], b["spot"]),
        "Wait for matching successive quote ticks",
    )

    def key(r):
        return r["expiry"], r["strike"], r["call"]

    earlier = {key(q): q for q in prior["rows"]}
    result = []
    for call in (True, False):
        same = [q for q in head["rows"] if q["call"] is call and key(q) in earlier]
        tx.require(same, "No matching wing")
        q = min(
            same, key=lambda r: (r["expiry"], abs(int(r["strike"]) - int(b["spot"])))
        )
        result.append((earlier[key(q)], q))
    return result


def samples(pin):
    url = f"https://app.hyperloop-fi.xyz/option/api/v2/quotes?chainId={pin['chainId']}"
    prior = None
    for _ in range(12):
        raw = tx.run("curl", "-fsS", "--max-time", "35", url)
        fresh = json.loads(raw)
        validate(fresh, pin)
        if prior:
            try:
                return prior, fresh, wings(prior, fresh)
            except RuntimeError:
                pass
        prior = fresh
        time.sleep(4)
    raise RuntimeError("Two compatible snapshots were not available")


@contextmanager
def isolated(chain, height):
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    args = [
        "anvil",
        "--silent",
        "--host",
        "127.0.0.1",
        "--port",
        str(port),
        "--chain-id",
        str(chain),
        "--fork-url",
        tx.NETWORKS[chain],
        "--fork-block-number",
        str(height),
        "--no-mining",
    ]
    node = subprocess.Popen(args)

    def local(method, *params):
        tx.require(node.poll() is None, "Local fork stopped")
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=180)
        try:
            payload = json.dumps(
                dict(jsonrpc="2.0", id=1, method=method, params=params)
            )
            conn.request("POST", "/", payload, {"Content-Type": "application/json"})
            answer = json.loads(conn.getresponse().read())
            tx.require(
                "result" in answer, method + " failed " + str(answer.get("error"))[:240]
            )
            return answer["result"]
        finally:
            conn.close()

    try:
        for _ in range(120):
            try:
                local_chain(
                    chain, local("web3_clientVersion"), int(local("eth_chainId"), 16)
                )
                break
            except OSError:
                time.sleep(0.5)
        else:
            raise RuntimeError("Local node not ready")
        yield local
    finally:
        node.terminate()
        try:
            node.wait(10)
        except subprocess.TimeoutExpired:
            node.kill()
            node.wait()


def run(chain):
    def manifest(sub):
        return json.loads(
            (ROOT.parent / "deployments" / sub / f"{chain}.json").read_text()
        )

    pin, desk = manifest("quotes"), manifest("chainlink")
    tx.require(
        chain in (421614, 46630)
        and chain == desk["chainId"] == pin["chainId"]
        and pin["book"] == desk["book"],
        "Unexpected deployment",
    )
    first, head, pairs = samples(pin)
    maker, book, cash, clearing = (
        pin["maker"],
        pin["book"],
        desk["quote"],
        desk["clearing"],
    )
    print(f"Forking {chain} at {head['block']} for two signed snapshots", flush=True)
    with isolated(chain, head["block"]) as rpc:
        anchor = rpc("eth_getBlockByNumber", "latest", False)
        tx.require(anchor["hash"].lower() == head["hash"].lower(), "Block changed")
        for address, digest in [
            (maker, pin["runtimeSha256"]),
            (book, desk["runtime"]["book"]),
        ]:
            blob = rpc("eth_getCode", address, "latest")
            tx.require(
                hashlib.sha256(bytes.fromhex(blob[2:])).hexdigest() == digest,
                "Runtime changed",
            )
        now = int(anchor["timestamp"], 16)
        tx.require(
            now >= head["tick"]["issuedAt"] and now + 45 < first["tick"]["deadline"],
            "Wrong fork time",
        )
        user = rpc("eth_accounts")[3]

        def read(address, sig, *args):
            return int(
                rpc(
                    "eth_call", dict(to=address, data=tx.calldata(sig, *args)), "latest"
                ),
                16,
            )

        def submit(address, sig, *args):
            nonlocal now
            tx.require(address in (book, cash, maker), "Unknown test contract")
            local_chain(chain, rpc("web3_clientVersion"), int(rpc("eth_chainId"), 16))
            now += 1
            rpc("evm_setNextBlockTimestamp", now)
            data = tx.calldata(sig, *args)
            receipt = rpc(
                "eth_sendTransaction",
                {"from": user, "to": address, "data": data, "gas": hex(10_000_000)},
            )
            rpc("evm_mine")
            status = rpc("eth_getTransactionReceipt", receipt)
            tx.require(status and status["status"] == "0x1", "Local call failed " + sig)

        def reserve(sheet, q, buy):
            t = sheet["tick"]
            fields = [
                q["expiry"],
                q["strike"],
                str(q["call"]).lower(),
                q["bid"],
                q["ask"],
                q["maxLots"],
                t["round"],
                t["spot"],
                t["updatedAt"],
                t["issuedAt"],
                t["deadline"],
            ]
            submit(
                maker,
                RESERVE,
                "(" + ",".join(map(str, fields)) + ")",
                str(buy).lower(),
                1,
                q["signature"],
            )
            oid = read(book, "orderCount()")
            tx.require(
                read(book, "executable(uint256)", oid) == 1, "Order not executable"
            )
            return oid

        def order(sheet, q, buy, oid):
            deadline = sheet["tick"]["deadline"]
            terms = f"({q['expiry']},{q['strike']},{str(q['call']).lower()})"
            price = q["ask"] if buy else q["bid"]
            request = f"({terms},{0 if buy else 2},{price},1,{deadline},0,0,{maker})"
            submit(book, SUBMIT, request, f"[{oid}]", 1)

        def bal():
            return read(cash, "balanceOf(address)", user)

        submit(cash, "faucet()")
        total = sum(int(q["ask"]) // 1000 for q, _ in pairs)
        tx.require(total <= bal(), "Insufficient faucet")
        submit(cash, "approve(address,uint256)", book, total)
        for ask, bid in pairs:
            currency = "lockedBase()" if ask["call"] else "lockedQuote()"
            expected = read(clearing, currency) + (
                100000 if ask["call"] else int(ask["strike"]) // 1000
            )
            balance = bal()
            n = read(book, "tradeCount()")
            order(first, ask, True, reserve(first, ask, True))
            tx.require(
                bal() == balance - int(ask["ask"]) // 1000
                and read(clearing, currency) == expected,
                "Incorrect opening debit or reserve",
            )
            order(head, bid, False, reserve(head, bid, False))
            tx.require(
                bal() == balance - int(ask["ask"]) // 1000 + int(bid["bid"]) // 1000
                and read(clearing, currency) == expected
                and read(book, "tradeCount()") == n + 2,
                "Incorrect resale credit or collateral changed",
            )
            print(
                chain,
                "call" if ask["call"] else "put",
                "buy and sell confirmed on local fork",
                read(book, "tradeCount()"),
                flush=True,
            )
        tx.require(
            read(cash, "allowance(address,address)", user, book) == 0, "Unused approval"
        )
    print(chain, "discarded local fork, no public broadcast", flush=True)


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--chain", type=int, choices=(421614, 46630), required=True)
    run(p.parse_args().chain)
