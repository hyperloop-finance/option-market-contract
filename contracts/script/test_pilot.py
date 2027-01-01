"""Offline controls for reproducible pilot evidence, including failed runs."""
import copy
import unittest

from pilot_check import BASE, TRANSITIONS, snapshot_headers, ensure_results, ensure_sizes, payments, phase_outcomes, keeper_window, late_recording


class PilotReportTest(unittest.TestCase):
    def test_late_recording_evidence_requires_both_exact_balances(self):
        ok = "emit LateRecording(round: 18446744073710367183, price: 74696767260, buyer: 303233, writer: 74696767, unpaid: 0)"
        self.assertEqual(late_recording(ok)["remainingUSDCAtoms"], 0)
        for bad in ("", ok + ok, ok.replace("303233", "303234"), ok.replace("unpaid: 0", "unpaid: 1")):
            with self.assertRaises(ValueError):
                late_recording(bad)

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

    def test_keeper_result_requires_adjacent_heights_and_both_exact_payouts(self):
        logs = "emit KeeperWindow(lastRejected: 453044904, firstAccepted: 453044905, round: 18446744073710367183, buyer: 303233, writer: 74696767)"
        self.assertEqual(keeper_window(logs)["firstAccepted"], 453044905)
        for bad in ("",logs+logs,logs.replace("453044904","453044903"),logs.replace("303233","303232"),
                    logs.replace("74696767","74696768"),logs.replace("18446744073710367183","0")):
            with self.assertRaises(ValueError):
                keeper_window(bad)

    def test_transition_pin_and_held_reserve_are_mandatory(self):
        headers = [{"number": hex(h), "hash": d} for h, d in TRANSITIONS]
        snapshot_headers("0xa4b1", headers, TRANSITIONS)
        with self.assertRaises(ValueError):
            snapshot_headers("0xa4b1", headers[:-1], TRANSITIONS)
        logs = """
        emit PhaseOutcome(expiry: 1776326400, recorded: true, round: 18446744073710367183, price: 74696767260, unpaid: 0)
        emit PhaseOutcome(expiry: 1776326400, recorded: false, round: 18446744073710367183, price: 74696767260, unpaid: 75000000)
        emit PhaseOutcome(expiry: 1788508800, recorded: true, round: 36893488147419172234, price: 80678832360, unpaid: 0)
        """
        phase_outcomes(logs)
        for bad in (logs.replace("false","true"), logs.replace("75000000","0"),
                    logs.replace("74696767260","1",1), logs.replace("80678832360","80678832359"),
                    logs.replace("18446744073710367183","2"), logs+logs, ""):
            with self.assertRaises(ValueError):
                phase_outcomes(bad)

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
