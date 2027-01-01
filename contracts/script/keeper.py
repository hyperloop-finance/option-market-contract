"""Bounded maintenance for immutable testnet books, from contracts/.

Dry-run by default. Re-read the chain on every run, never send a pending job
twice and never select a refund or payout destination on the caller's behalf.
"""

import argparse
import hashlib
import json
import os
import time
from collections import Counter
from pathlib import Path
from typing import NamedTuple

import testnet as tx
from history import verified_hint
from exchange import words

ROOT = Path(".local")
CHAINS = (421614, 46630)
EVENT = "Cancelled(uint256,address,uint32,uint128)"


class Order(NamedTuple):
    id: int
    maker: str
    expiry: int
    side: int
    price: int
    lots: int
    deadline: int
    remaining: int
    cancelled: bool


class Series(NamedTuple):
    key: str
    expiry: int
    issued: int
    recorded: bool
    allocated: bool


def check(ok, why="Invalid book data"):
    if not ok:
        raise ValueError(why)


def addr(n):
    check(0 < n < 2**160)
    return "0x" + format(n, "040x")


def bit(n):
    check(n in (0, 1))
    return bool(n)


def chunks(rows, size=16):
    for i in range(0, len(rows), size):
        yield rows[i : i + size]


def release_plan(rows, now, retire=None, only=None):
    seen = set()
    result = []
    for o in rows:
        check(o.id > 0 and o.id not in seen and o.side in (0, 1, 2) and 0 < o.deadline <= o.expiry)
        check(0 <= o.remaining <= o.lots and o.lots > 0 and o.price > 0 and o.price % 10000 == 0)
        seen.add(o.id)
        if o.cancelled or not o.remaining or (only is not None and o.maker != only):
            continue
        if (retire is None and o.deadline <= now) or (o.maker == retire and now < o.deadline):
            result.append(o)
    return result


def credit(o):
    return o.price * o.remaining // 1000 if o.side == 0 else 0


def refunds(rows):
    out = Counter()
    for o in rows:
        if credit(o):
            out[o.maker] += credit(o)
    return dict(out)


def confirm_cancel(batch, seen):
    expected = [(o.id, o.maker, o.remaining, credit(o)) for o in batch]
    check(seen == expected, "Cancellation log did not reconcile")


def decode_orders(data, start, n):
    end = 3 + n * 14
    check(len(data) == end + 1 + n and list(data[:3]) == [64, 32 * end, n] and data[end] == n)
    result = []
    for j in range(n):
        i = 3 + j * 14
        bit(data[end + 1 + j])
        result.append(
            Order(
                start + j,
                addr(data[i]),
                data[i + 1],
                data[i + 4],
                data[i + 5],
                data[i + 6],
                data[i + 7],
                data[i + 11],
                bit(data[i + 13]),
            )
        )
    return result


def closed(s, redeemed_long, redeemed_short, outstanding):
    check(0 <= redeemed_long <= s.issued and 0 <= redeemed_short <= s.issued)
    if redeemed_long == redeemed_short == s.issued:
        check(s.allocated and outstanding == 0, "A closed reserve still has liabilities")
        return True
    return False


def stage(s, now):
    if not s.issued:
        return "empty"
    if now < s.expiry:
        return "open"
    if s.allocated:
        return "claims"
    return "use-cache" if s.recorded else "needs-price"


def claim_sides(record):
    longs, shorts, long_paid, short_paid = record
    return [
        long_side
        for long_side, count, paid in (
            (True, longs, bit(long_paid)),
            (False, shorts, bit(short_paid)),
        )
        if count and not paid
    ]


def check_action(chain, action, confirm):
    check(
        chain in CHAINS and action in ("expire", "retire-maker", "settle", "report"), "Testnet only"
    )
    check(
        action != "retire-maker" or confirm,
        "Retiring live demo orders requires --confirm-demo-only",
    )


def configure(chain, broadcast):
    check(chain in CHAINS, "Only pinned test chains")
    tx.chain, tx.url = chain, tx.NETWORKS[chain]
    m = json.loads(Path(f"../deployments/chainlink/{chain}.json").read_bytes())
    check(m["chainId"] == chain == int(tx.rpc("eth_chainId"), 16) and not m["sandbox"])
    check(m["quote"] == tx.CASH and m["underlying"] == tx.BASE)
    for key in ("book", "lens", "maker", "quote", "clearing", "settlement", "oracle"):
        check(tx.digest(m[key]) == m["runtime"][key], f"Runtime mismatch for {key}")
    check(addr(*words(tx.read(m["maker"], "operator()"))) == tx.SIGNER)
    check(addr(*words(tx.read(m["maker"], "book()"))) == m["book"])
    if broadcast:
        check(
            not tx.run("git", "status", "--porcelain")
            and tx.run("git", "rev-parse", "HEAD")
            == tx.run("git", "ls-remote", "origin", "refs/heads/main").split()[0],
            "Use a clean checkout of published main",
        )
        ROOT.mkdir(exist_ok=True)
        tx.wallet = [
            "--keystore",
            os.environ["TESTNET_KEYSTORE"],
            "--password-file",
            os.environ["TESTNET_PASSWORD_FILE"],
        ]
        check(
            tx.run("cast", "wallet", "address", *tx.wallet).lower() == tx.SIGNER,
            "Wrong test operator",
        )
        tx.state = ROOT / f"keeper-{chain}-{m['book']}.json"
        tx.hashes = json.loads(tx.state.read_bytes()) if tx.state.exists() else {}
        check(
            tx.rpc("eth_getTransactionCount", tx.SIGNER, "pending")
            == tx.rpc("eth_getTransactionCount", tx.SIGNER, "latest"),
            "Operator transaction pending",
        )
    return m


def read_at(block, target, sig, *args):
    return words(tx.rpc("eth_call", dict(to=target, data=tx.calldata(sig, *args)), block))


def pages(total):
    for offset in range(0, total, 32):
        yield offset + 1, min(32, total - offset)


def snapshot(m):
    header = tx.rpc("eth_getBlockByNumber", "latest", False)
    block, now = header["number"], int(header["timestamp"], 16)
    check(abs(now - time.time()) < 90, "Stale chain head")
    summary = read_at(block, m["lens"], "summary()")
    keys = ["book", "manager", "underlying", "quote", "oracle", "clearing", "settlement"]
    check(len(summary) == 13 and [addr(x) for x in summary[:7]] == [m[k] for k in keys])
    count, size, trades, escrow, base, cash = summary[7:]
    orders, series = [], {}
    for start, n in pages(size):
        data = read_at(block, m["book"], "orderPage(uint256,uint256)", start, n)
        orders.extend(decode_orders(data, start, n))
    reserves = [0, 0]
    listed = set()
    for start, n in pages(count):
        data = read_at(block, m["lens"], "instruments(uint256,uint256)", start, n)
        check(len(data) == 2 + 13 * n and data[:2] == (32, n))
        for i in range(2, len(data), 13):
            key = "0x" + format(data[i], "064x")
            check(key not in listed)
            listed.add(key)
            s = Series(key, data[i + 1], data[i + 5], bit(data[i + 7]), bit(data[i + 9]))
            reserves[int(bit(data[i + 3]))] += data[i + 6]
            if s.issued:
                v = addr(data[i + 4])
                asset = m["underlying" if bit(data[i + 3]) else "quote"]
                check(
                    read_at(block, asset, "balanceOf(address)", v)[0] >= data[i + 6],
                    "Reserve deficit",
                )
                series[key] = (
                    s,
                    v,
                    data[i + 6],
                    closed(s, data[i + 11], data[i + 12], data[i + 6]),
                )
    check(reserves == [cash, base], "Vault balances disagree")
    check(sum(credit(o) for o in orders if not o.cancelled) == escrow, "Order escrow disagrees")
    check(read_at(block, m["quote"], "balanceOf(address)", m["book"])[0] >= escrow, "Bid deficit")
    check(tx.rpc("eth_getBlockByNumber", block, False)["hash"] == header["hash"], "Changed block")
    print(
        json.dumps(
            dict(
                chainId=m["chainId"],
                block=int(block, 16),
                time=now,
                orders=len(orders),
                bidEscrow=escrow,
                putReserve=cash,
                callReserve=base,
                fills=trades,
                funded=[
                    dict(
                        key=s.key,
                        expiry=s.expiry,
                        lots=s.issued,
                        outstanding=amount,
                        status="closed" if done else stage(s, now),
                    )
                    for s, _, amount, done in series.values()
                ],
            )
        ),
        flush=True,
    )
    return block, now, orders, series, trades, header["hash"]


def send(tag, target, sig, *args):
    data = tx.calldata(sig, *args)
    task = tag + "-" + hashlib.sha256(data.encode()).hexdigest()[:24]
    # eth_estimateGas in tx.send checks every call immediately before signing.
    return tx.send(task, target, data)


def release(m, batch, retire=False):
    target = m["maker" if retire else "book"]
    if retire:
        check(all(o.maker == target for o in batch), "Foreign live order")
    ids = "[" + ",".join(str(o.id) for o in batch) + "]"
    receipt = send("retire" if retire else "refund", target, "cancel(uint256[])", ids)
    event = tx.run("cast", "keccak", EVENT)
    events = []
    for log in receipt["logs"]:
        topics = log["topics"]
        if log["address"].lower() == m["book"] and topics and topics[0] == event:
            check(len(topics) == 3)
            events.append((int(topics[1], 16), addr(int(topics[2], 16)), *words(log["data"])))
    confirm_cancel(batch, events)
    print(
        json.dumps(
            dict(
                transaction=receipt["transactionHash"],
                cancellations=len(batch),
                bidRefunds=refunds(batch),
            )
        ),
        flush=True,
    )


def observation(m, expiry):
    if m["chainId"] == 421614:
        rid, p = verified_hint(m, expiry)
    else:
        rid, p, message = words(tx.read(m["oracle"], "report(uint64)", expiry))
        check(
            message and rid, "Pending CCIP delivery. Verify source dispatch with script/oracle.py"
        )
    check(
        rid
        and p > 0
        and words(tx.read(m["oracle"], "priceAt(uint64,uint80)", expiry, rid)) == (p,),
        "Unverified fixing",
    )
    return rid


def settle(m, sample, broadcast, limit):
    block, now, _, catalog, n, digest = sample
    pending = {s.key: (s, v) for s, v, _, done in catalog.values() if s.expiry <= now and not done}
    if not pending:
        return
    holders = {key: set() for key in pending}
    for start, count in pages(n):
        data = read_at(block, m["book"], "tradePage(uint256,uint256)", start, count)
        check(len(data) == 2 + 10 * count and data[:2] == (32, count))
        for i in range(2, len(data), 10):
            key = "0x" + format(data[i], "064x")
            if key in holders:
                holders[key].update((addr(data[i + 3]), addr(data[i + 4])))
    check(tx.rpc("eth_getBlockByNumber", block, False)["hash"] == digest)
    failures = []
    for key, (s, v) in pending.items():
        try:
            if not s.allocated:
                rid = 0 if s.recorded else observation(m, s.expiry)
                print("Finalize", key, rid)
                if not broadcast:
                    continue
                if limit <= 0:
                    break
                send("fix", m["book"], "finalize(bytes32,uint80)", key, rid)
                limit -= 1
            for holder in sorted(holders[key]):
                for wing in claim_sides(words(tx.read(v, "position(address)", holder))):
                    print("Claim", key, holder, wing)
                    if broadcast and limit > 0:
                        send(
                            "pay",
                            m["book"],
                            "claim(bytes32,address,bool)",
                            key,
                            holder,
                            str(wing).lower(),
                        )
                        limit -= 1
        except (RuntimeError, ValueError) as err:
            failures.append((key, str(err)[:160]))
    check(not failures, f"Reconcile pending series: {failures}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--chain", required=True, type=int, choices=CHAINS)
    parser.add_argument(
        "--action", choices=("expire", "report", "settle", "retire-maker"), default="report"
    )
    parser.add_argument("--confirm-demo-only", action="store_true")
    parser.add_argument("--broadcast", action="store_true")
    parser.add_argument("--limit", default=8, type=int, choices=range(1, 17))
    a = parser.parse_args()
    check_action(a.chain, a.action, a.confirm_demo_only)
    check(a.action != "report" or not a.broadcast, "Reports never send transactions")
    m = configure(a.chain, a.broadcast)
    only = m["maker"] if a.confirm_demo_only else None
    check(not only or a.action in ("expire", "retire-maker"), "Scope is for cancellation only")
    sample = snapshot(m)
    if a.action == "settle":
        settle(m, sample, a.broadcast, a.limit)
    else:
        retire = a.action == "retire-maker"
        plan = release_plan(sample[2], sample[1], m["maker"] if retire else None, only)
        print(
            json.dumps(
                dict(
                    cancellable=len(plan),
                    bids=sum(o.side == 0 for o in plan),
                    refundAtoms=refunds(plan),
                )
            )
        )
        if a.broadcast:
            for batch in list(chunks(plan))[: a.limit]:
                release(m, batch, retire)
    if a.broadcast:
        after = snapshot(m)
        if a.action == "settle":
            check(
                not any(s.expiry <= after[1] and not done for s, v, z, done in after[3].values()),
                "Unpaid series remain",
            )
        else:
            left = release_plan(after[2], after[1], m["maker"] if retire else None, only)
            check(not left, "More cancellable orders remain. Rerun after receipt reconciliation")


if __name__ == "__main__":
    main()
