"""Integrity and disclosure boundaries of the public review export."""
import hashlib
import io
import unittest
import zipfile

import review_bundle as review


class ReviewBundleTests(unittest.TestCase):
    def test_only_public_review_inputs_are_selected(self):
        for path in [
            "contracts/src/pilot/PilotFixing.sol",
            "contracts/fork/ProxyPhase.t.sol",
            "contracts/abi/PilotLens.json",
            "contracts/integration/uniswap.py",
            review.PAPER,
        ]:
            self.assertTrue(review.allowed(path), path)
        for path in [
            "frontend/src/transactions.ts",
            "backend/ops/pilot/history.json",
            ".env",
            "contracts/cache/foo.sol",
            "contracts/.local/../src/Pilot.sol",
            "contracts/src/../../secret.sol",
            "contracts/script/testnet.py",
            "contracts/src/.env",
            "contracts/broadcast/run.json",
            "contracts/integration/testnet_fork.py",
            "whitepaper/unpublished.pdf",
            "contracts/src/irrelevant.key",
        ]:
            self.assertFalse(review.allowed(path), path)

    def test_fixed_file_order_exact_content_checksums_and_no_directory_traversal(self):
        rows = {"source/A.sol": b"contract A {}", "manifest.json": b"{}\n"}
        payload = review.pack(rows)
        self.assertEqual(payload, review.pack(dict(reversed(list(rows.items())))))
        with zipfile.ZipFile(io.BytesIO(payload)) as z:
            self.assertEqual(z.namelist(), sorted([*rows, "SHA256SUMS"]))
            sums = z.read("SHA256SUMS").decode().splitlines()
            self.assertEqual(
                sums, [hashlib.sha256(rows[p]).hexdigest() + "  " + p for p in sorted(rows)]
            )
        for name in ("../bad", "SOURCE/../foo", "/tmp/demo", "x\\evil", "a\nb", "SHA256SUMS"):
            with self.assertRaises(ValueError):
                review.pack({name: b"invalid"})

    def test_local_coverage_rejects_missing_and_duplicate_records(self):
        sample = "TN:\nSF:src/pilot/Example.sol\nDA:4,0\nDA:9,8\nLH:1\nLF:2\nBRF:1\nBRH:0\nBRDA:4,1,2,-\nFNF:1\nFNH:1\nend_of_record\n"
        paths = {"contracts/src/pilot/Example.sol"}
        data = review.parse_coverage(sample, paths)
        self.assertEqual(data["totals"]["lines"], {"hit": 1, "found": 2})
        self.assertEqual(data["files"][next(iter(paths))]["unhitBranches"], [4])
        for bad in (
            "",
            sample + sample,
            sample.replace("LH:1", "LH:3"),
            sample.replace("LF:2", "LF:3"),
            sample.replace("BRH:0", "BRH:1"),
            sample.replace("FNH:1", ""),
        ):
            with self.assertRaises(ValueError):
                review.parse_coverage(bad, paths)

    def test_incomplete_or_misleading_evidence_cannot_be_packaged(self):
        revision = "1" * 40
        doc = review.expected(revision, {"example": 1})
        doc["finishedAt"] = "2026-12-27T08:16:27.503822+00:00"
        review.verify(doc, revision, {"example": 1})
        for key, value in [
            ("commit", "2" * 40),
            ("dirty", True),
            ("readyForMainnet", True),
            ("mode", "local"),
            ("localCases", 74),
            ("forkCases", 6),
            ("upstreamCases", 3),
            ("invariantCalls", 131072),
            ("phaseOutcomes", []),
            ("transitionBlocks", []),
            ("keeperWindow", {}),
            ("payments", {}),
            ("artifacts", {}),
            ("finishedAt", "yesterday"),
            ("unexpectedField", "redact"),
            ("dirty", 0),
        ]:
            with self.subTest(key=key), self.assertRaises(ValueError):
                review.verify(dict(doc, **{key: value}), revision, {"example": 1})
        doc["phaseOutcomes"][1]["remainingUSDCAtoms"] = 0
        with self.assertRaises(ValueError):
            review.verify(doc, revision, {"example": 1})


if __name__ == "__main__":
    unittest.main()
