import unittest
from quotes import check_runtime, check_signer
import testnet as tx


class MakerRelease(unittest.TestCase):
    def test_only_declared_immutable_links_may_differ(self):
        ref = {
            "object": "0x6000" + "00" * 32 + "1234",
            "immutableReferences": {"33": [{"start": 2, "length": 32}]},
        }
        runtime = "0x6000" + "00" * 12 + "23" * 20 + "1234"
        signer = "0x" + "23" * 20
        check_runtime(runtime, ref, {signer})
        for code, links in [
            (runtime[:-2], {signer}),
            (runtime[:-2] + "00", {signer}),
            (runtime, {tx.SIGNER}),
        ]:
            with self.assertRaises(ValueError):
                check_runtime(code, ref, links)

    def test_no_operator_or_unrelated_address_as_attestor(self):
        for address in [tx.ZERO, tx.SIGNER, tx.CASH, "0x", "", None]:
            with self.assertRaises(ValueError):
                check_signer(address, {tx.CASH})
        check_signer("0x" + "31" * 20, {tx.CASH})


if __name__ == "__main__":
    unittest.main()
