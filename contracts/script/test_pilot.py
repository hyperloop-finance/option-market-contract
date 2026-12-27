"""Offline controls for reproducible pilot evidence, including failed runs."""
import copy
import unittest

from pilot_check import BASE, snapshot_headers, ensure_results, ensure_sizes, payments


class PilotReportTest(unittest.TestCase):
    def test_snapshot_not_bound_to_chain_or_header_is_refused(self):
        headers = [{"number": hex(h), "hash": d} for h, d in BASE]
        snapshot_headers("0xa4b1", headers)
        for case in ("wrong-chain", "swapped", "short", "bad-hash", "bad-height"):
            data = copy.deepcopy(headers)
            if case == "swapped":
                data.reverse()
            if case == "short":
                data.pop()
            if case == "bad-hash":
                data[-1]["hash"] = "0x" + "0" * 64
            if case == "bad-height":
                data[0]["number"] = "0x42"
            with self.assertRaises(ValueError):
                snapshot_headers("0x1" if case == "wrong-chain" else "0xa4b1", data)

    def test_no_filtered_skipped_or_mixed_runs_are_green(self):
        run = "[PASS] testA() (gas: 1)\n[PASS] testB() (gas: 1)\nRan 2 test suites in 1.3s (2s CPU time): 2 tests passed, 0 failed, 0 skipped (2 total tests)"
        self.assertEqual(ensure_results(run, ["testA", "testB"], 2), 2)
        for rejected in ("", run.replace("testB", "other"), run.replace("0 skipped", "1 skipped"),
                         run.replace("0 failed", "1 failed"), run.replace("2 total", "3 total"), run + "\n[FAIL]"):
            with self.assertRaises(ValueError):
                ensure_results(rejected, ["testA", "testB"], 2)

    def test_size_counts_constructor_arguments(self):
        ensure_sizes(24576, 49152 - 192, 192)
        for n, m in ((24577, 1), (42, 49152 - 191), (0, 1), (1, 0)):
            with self.assertRaises(ValueError):
                ensure_sizes(n, m, 192)

    def test_payout_evidence_is_strict_and_requires_both_assets(self):
        logs = """
        emit Fixing(round: 36893488147419248164 [3.689e19], price: 49177970000 [4.917e10])
        emit Payment(isCall: false, initial: 100000000 [1e8], longReceived: 1644060 [1.644e6], shortReceived: 98355940 [9.835e7])
        emit Payment(isCall: true, initial: 200000 [2e5], longReceived: 4791, shortReceived: 195209 [1.952e5])
        """
        self.assertEqual(payments(logs)["call"]["buyer"], 4791)
        for bad in (logs.replace("1644060", "1644061"), logs.replace("true", "false"),
                    logs.replace("49177970000", "49205364000"), logs[:-115], logs + logs):
            with self.assertRaises(ValueError):
                payments(bad)


if __name__ == "__main__":
    unittest.main()
