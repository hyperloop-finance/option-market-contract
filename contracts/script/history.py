"""Resolve a historical hint on the immutable testnet books. No price override."""

from functools import cache
import testnet as tx
from exchange import FEED, words


def require_history(ok):
    if not ok:
        raise ValueError("Missing or ambiguous active Chainlink history. Keep the reserve pending.")


def first(left, right, yes):
    while left < right:
        mid = (left + right) // 2
        if yes(mid):
            right = mid
        else:
            left = mid + 1
    require_history(yes(left))
    return left


def archived(expiry, start, end, inspect, stamp):
    """Binary searches over L2 heights, then IDs in the original active phase.

    A successor may publish before activation. A retired source may continue
    publishing. Require proof from the historical proxy before considering a
    direct hint. A phase change within the required bracket is a hard stop.
    """
    require_history(start < end and inspect(start)[0] < expiry <= inspect(end)[0])
    before = first(start, end, lambda i: inspect(i)[0] >= expiry) - 1
    time0, prior, observed = inspect(before)
    phase = prior >> 64
    require_history(phase and 0 < observed <= time0 < expiry and expiry - observed <= 3600)
    require_history(stamp(prior) == observed)

    def finished(i):
        _, rid, t = inspect(i)
        return rid >> 64 != phase or t >= expiry

    at = first(before + 1, end, finished)
    time1, last, update = inspect(at)
    require_history(
        last >> 64 == phase and last > prior and expiry <= update <= time1 and stamp(last) == update
    )
    candidate = first(prior + 1, last, lambda r: stamp(r) >= expiry)
    previous, selected = stamp(candidate - 1), stamp(candidate)
    require_history(
        0 < previous < expiry <= selected <= update
        and expiry - previous <= 3600
        and selected - expiry <= 3600
    )
    return candidate


def verified_hint(record, expiry):
    """Arbitrum Sepolia only. Re-validate with the same priceAt used on-chain."""
    source = record["oracle"]
    require_history(tx.chain == 421614 == record["chainId"] and record["pricing"]["feed"] == FEED)
    current, _, _ = words(tx.read(source, "latest()"))
    if current >> 64 == int(record["seedReference"]["round"]) >> 64:
        rid, p = words(tx.read(source, "locate(uint64)", expiry))
    else:
        head = tx.rpc("eth_getBlockByNumber", "latest", False)
        query = tx.calldata("latest()")

        @cache
        def inspect(height):
            block = tx.rpc("eth_getBlockByNumber", hex(height), False)
            require_history(int(block["number"], 16) == height)
            rid, value, t = words(tx.rpc("eth_call", dict(to=source, data=query), hex(height)))
            require_history(value > 0 and 0 < t <= int(block["timestamp"], 16))
            return int(block["timestamp"], 16), rid, t

        @cache
        def stamp(rid):
            actual, value, _, time, answered = words(tx.read(FEED, "getRoundData(uint80)", rid))
            require_history(actual == rid and answered >= rid and 0 < value < 2**255 and time > 0)
            return time

        rid = archived(expiry, record["block"], int(head["number"], 16), inspect, stamp)
        require_history(
            tx.rpc("eth_getBlockByNumber", head["number"], False)["hash"] == head["hash"]
        )
        p = words(tx.read(FEED, "getRoundData(uint80)", rid))[1] // 100
    require_history(
        rid and p > 0 and words(tx.read(source, "priceAt(uint64,uint80)", expiry, rid)) == (p,)
    )
    return rid, p
