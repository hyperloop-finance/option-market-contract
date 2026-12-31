"""Safety contracts for the testnet exit worker. No secrets or RPC."""

import unittest
import keeper as k

M = "0x" + "11" * 20
N = "0x" + "22" * 20
BOOK = "0x" + "33" * 20
KEY = "0x" + "ab" * 32


def order(num=1, maker=M, side=0, lots=5, left=2, end=100, cancelled=0, price=1_730_000_000):
    return k.Order(num, maker, 200, side, price, lots, end, left, bool(cancelled))


class Exits(unittest.TestCase):
    def test_demo_scope_cannot_touch_expired_bids_of_other_holders(self):
        rows = [order(1, N), order(2, M), order(3, M, end=101)]
        self.assertEqual([o.id for o in k.release_plan(rows, 100, only=M)], [2])

    def test_legacy_operator_fee_accounts_for_pending_base_and_respects_absolute_cap(self):
        self.assertEqual(k.tx.operator_gas(21_194_000, 21_404_000), 42_808_000)
        self.assertEqual(k.tx.operator_gas(20_000_000, 10_000_000), 24_000_000)
        for price, base in [(100_000_000, 1), (0, 123), (1, 51_000_000), (1000, 0)]:
            with self.assertRaises(RuntimeError):
                k.tx.operator_gas(price, base)

    def test_retain_only_one_completion_per_vault_and_block(self):
        state = k.Series(KEY, 100, 5, True, True)
        self.assertFalse(k.closed(state, 5, 4, 0))
        self.assertTrue(k.closed(state, 5, 5, 0))
        with self.assertRaises(ValueError):
            k.closed(state, 5, 5, 1)

    def test_release_only_unfilled_at_deadline_never_redirects_or_double_counts(self):
        rows = [
            order(),
            order(2, end=101),
            order(3, N, 1),
            order(4, N, cancelled=1),
            order(5, left=0),
        ]
        plan = k.release_plan(rows, 100)
        self.assertEqual([o.id for o in plan], [1, 3])
        self.assertEqual(k.refunds(plan), {M: 3_460_000})
        self.assertEqual(k.refunds(k.release_plan(rows, 99)), {})
        self.assertEqual(k.release_plan([order(cancelled=1)], 100), [])

    def test_replace_mode_is_exclusive_to_operator_maker(self):
        rows = [order(), order(2, N, 1), order(3, M, 1, end=180), order(4, N, end=180)]
        self.assertEqual([o.id for o in k.release_plan(rows, 100, retire=M)], [3])
        self.assertEqual(k.release_plan(rows, 100, retire=BOOK), [])

    def test_reject_duplicate_or_invalid_rows(self):
        for rows in ([order(), order()], [order(left=6)], [order(price=12345)], [order(end=201)]):
            with self.assertRaises(ValueError):
                k.release_plan(rows, 100)

    def test_batch_limits_and_dead_asks_are_not_refunds(self):
        rows = [order(i + 1, side=(i % 2)) for i in range(35)]
        self.assertEqual([len(batch) for batch in k.chunks(rows)], [16, 16, 3])
        self.assertEqual(k.refunds(rows), {M: 62_280_000})

    def test_short_or_corrupt_rpc_page_rejected(self):
        row = [int(M, 16), 200, 49_000_000_000, 0, 0, 1_730_000_000, 5, 100, 0, 0, 0, 2, 30, 0]
        data = [64, 544, 1, *row, 1, 0]
        self.assertEqual(k.decode_orders(data, 1, 1), [order()])
        for broken in (data[:-1], [0, *data[1:]], [*data[:-1], 2], [*data[:3], 2**160, *data[4:]]):
            with self.assertRaises(ValueError):
                k.decode_orders(broken, 1, 1)

    def test_only_original_recipient_exact_refund_counts_as_success(self):
        seen = [(1, M, 2, 3_460_000), (2, N, 2, 0)]
        rows = [order(), order(2, N, 1)]
        k.confirm_cancel(rows, seen)
        for wrong in (
            seen[1:],
            [*seen, seen[1]],
            [(1, N, 2, 3_460_000), seen[1]],
            [(1, M, 2, 3_459_999), seen[1]],
        ):
            with self.assertRaises(ValueError):
                k.confirm_cancel(rows, wrong)

    def test_cached_settlement_available_without_live_index(self):
        base = dict(key=KEY, expiry=100, issued=2, recorded=True, allocated=False)
        self.assertEqual(k.stage(k.Series(**base), 99), "open")
        self.assertEqual(k.stage(k.Series(**base), 100), "use-cache")
        self.assertEqual(k.stage(k.Series(**{**base, "issued": 0}), 101), "empty")
        self.assertEqual(k.stage(k.Series(**{**base, "recorded": False}), 101), "needs-price")
        self.assertEqual(k.stage(k.Series(**{**base, "allocated": True}), 101), "claims")

    def test_differentiate_missing_price_from_zero_payoff(self):
        self.assertEqual(k.claim_sides([2, 1, 0, 1]), [True])
        self.assertEqual(k.claim_sides([2, 1, 1, 1]), [])
        self.assertEqual(k.claim_sides([0, 2, 0, 0]), [False])
        with self.assertRaises(ValueError):
            k.claim_sides([1, 0, 3, 0])

    def test_wrong_chain_and_unsafe_apply_refused(self):
        for chain in (1, 42161, 31337):
            with self.assertRaises(ValueError):
                k.check_action(chain, "expire", False)
        with self.assertRaises(ValueError):
            k.check_action(421614, "retire-maker", False)


if __name__ == "__main__":
    unittest.main()
