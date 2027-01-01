"""The local replay must reject wrong venues and stale data before starting."""

import importlib.util
from pathlib import Path
import unittest

spec = importlib.util.spec_from_file_location(
    "rehearsal", Path(__file__).resolve().parents[1] / "integration/quote_fork.py"
)
replay = importlib.util.module_from_spec(spec)
spec.loader.exec_module(replay)


class ReplayInputs(unittest.TestCase):
    def setUp(self):
        self.pin = {"chainId": 421614, "book": "book", "maker": "maker", "block": 101}
        self.tick = {
            "spot": "49000000000",
            "round": "83",
            "updatedAt": 91,
            "issuedAt": 105,
            "deadline": 225,
        }
        self.rows = [
            dict(
                expiry=28800,
                call=c,
                strike="49000000000",
                bid="30000",
                ask="40000",
                maxLots=1,
                signature="0x" + "ab" * 65,
            )
            for c in [True, False]
        ]
        self.sheet = dict(
            venue=self.pin,
            tick=self.tick,
            block=105,
            hash="0x" + "a" * 64,
            rows=self.rows,
        )

    def test_header_pins(self):
        replay.validate(self.sheet, self.pin)
        for change in (
            {"venue": {}},
            {"block": 50},
            {"hash": "f"},
            {"rows": []},
            {"tick": dict(self.tick, deadline=227)},
        ):
            with self.assertRaises(RuntimeError):
                replay.validate(dict(self.sheet, **change), self.pin)

    def test_compatible_terms_and_distinct_signed_batches(self):
        prior = dict(
            self.sheet, tick=dict(self.tick, issuedAt=100, deadline=215), block=102
        )
        self.assertEqual(len(replay.wings(prior, self.sheet)), 2)
        for change in (
            {"tick": self.tick},
            {"rows": self.rows[:1]},
            {"tick": dict(prior["tick"], round="55")},
        ):
            with self.assertRaises(RuntimeError):
                replay.wings(dict(prior, **change), self.sheet)

    def test_local_only(self):
        with self.assertRaises(RuntimeError):
            replay.local_chain(1, "anvil", 1)
        with self.assertRaises(RuntimeError):
            replay.local_chain(421614, "geth", 421614)
        with self.assertRaises(RuntimeError):
            replay.local_chain(421614, "anvil", 46630)
        replay.local_chain(46630, "anvil/v1", 46630)
