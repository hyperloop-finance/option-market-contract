"""Historical first-observation selection at a proxy migration."""

import unittest
from history import archived

P = 1 << 64
Q = 2 << 64


class HistoricalTest(unittest.TestCase):
    def setUp(self):
        self.blocks = [
            (970, P + 3, 952),
            (995, P + 4, 981),
            (1000, P + 4, 981),
            (1040, P + 5, 1020),
            (1040, Q + 2, 1001),
            (1090, Q + 3, 1080),
        ]
        self.reports = {P + 3: 952, P + 4: 981, P + 5: 1020, Q + 1: 981, Q + 2: 1001, Q + 3: 1080}

    def find(self):
        return archived(
            1000, 0, len(self.blocks) - 1, lambda i: self.blocks[i], self.reports.__getitem__
        )

    def test_only_active_history_at_expiry_qualifies(self):
        self.assertEqual(self.find(), P + 5)

    def test_no_phase_substitution_or_report_from_retired_feed(self):
        self.blocks[3] = (1030, Q + 2, 1001)
        with self.assertRaises(ValueError):
            self.find()

    def test_missing_data_and_stale_or_changed_neighbor_block(self):
        for bad in (0, 1000, 1001):
            self.reports[P + 4] = bad
            with self.assertRaises(ValueError):
                self.find()

    def test_earliest_of_multiple_reports_in_one_block(self):
        self.blocks[3] = (1040, P + 6, 1030)
        self.reports[P + 6] = 1030
        self.assertEqual(self.find(), P + 5)

    def test_no_future_or_unconfirmed_head(self):
        self.blocks = self.blocks[:3]
        with self.assertRaises(ValueError):
            self.find()


if __name__ == "__main__":
    unittest.main()
