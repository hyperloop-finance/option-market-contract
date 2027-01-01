"""Run local acceptance checks and optionally the Arbitrum lifecycle and feed transitions.

Run from contracts/ after integration/uniswap.py has verified the upstream bytecode.
No deploy entry point, keystore, signer, transaction submission or mainnet enable switch.
"""
import argparse
import datetime
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
from urllib.parse import urlsplit


ROOT = Path(__file__).resolve().parents[1]
BASE = (
    (536759517, "0x55598e333c4b3fd122137c5b0a8ed24944a1dc7aa1aa792c9a9d8eb469a21006"),
    (537059517, "0x26aabcd1ad2e2b6ce6eba82b964f5af6bf2178bf1465a138b2bc46a457a3f459"),
)
TRANSITIONS = (
    (452912770, "0x1c594d26b6d81e1803df94210874faa65987df54c7f0a8fce39f0b2d59a710a5"),
    (453044904, "0xfdc7742e5ad5848c570a5997e24b5ce91adabdafe3453b362f8eddea5d2ff652"),
    (453044905, "0xc0c175648c5dda2fe68b326049ddb37efc188c5245b8fe54ea41f2b7c1e22726"),
    (453157231, "0x36aeeba07a21ba9f5cea2b5669cdb7358c9e16ea3b59db27d04e5578a9862b4b"),
    (453157232, "0xcfe56b342a4657475ecb791c38ee295ada8636014f1ff1c1f4eca7ea5f89c83c"),
    (453161770, "0xcdaea483ed8ce8a53a6eb8fcb965a3f5250851b024cf0bbe984e353f7ff98a58"),
    (453161771, "0xa60fa81d2baf94b540c209d7faa567cd665e2b1e3178309a1cd0c03162f3a78e"),
    (501430018, "0xd2319a628757d5b6342edc17468df741152dddcb44daef23d722f3a526f2621e"),
    (501430019, "0x39acb20a2913675f795c008068831cbd36f18e35baf83d5b68ed772b9ff7c431"),
    (501900019, "0xdbcd5841f0d0a83d1ea8721cf1bb4bb9ba95b8cc3cb4c88e7a3c1003390b4aed"),
)
FORK_CASES = ["testPinnedAssetsAndSwaps", "testExactSizingAsInClient", "testOpenFillBothWingsStopRefundFixAndRedeem"]
FORK_CASES.extend([
    "testUnprivilegedRecordingAtEarliestConfirmedBlockProtectsBothHolders",
    "testBtcUpgradeAfterRecordingPreservesHolderClaims",
    "testBtcUpgradeBeforeFirstRecordingKeepsPrincipalLocked",
    "testPinnedHistoryCanFirstRecordAfterTheSwitch",
    "testCashUpgradeWithoutAdvanceSignalAllowsRefundAndBtcSettlement",
])
CHECKS = [
    "testBoundHistoryAllowsLateFirstFixingAndStopsIntake",
    "testRemappingTheOpeningPhaseInvalidatesTheHint",
    "testReplacementRoundCanNeverSupplyTheStrikeOutcome",
    "testAbsentOpeningBracketStillBlocksAfterRetirement",
    "testRetirementPreservesUptimeAndConfirmationRequirements",
    "testRetirementDoesNotMakeALateOrOutOfOrderReportValid",
    "testPendingReplacementStopsEveryNewRiskCheckWithoutChangingFixing",
    "testNoFirstRecordingAfterBtcProxyTransitionEvenWithOldReports",
    "testPendingUpgradeStopsEntryAndKeepsEscrowAndExistingClaimsAvailable",
    "testFullTenSeriesTermUsesOnePriceAndBothCapsClear",
    "testNoPremiumCreditedWhenMockTransferDeliversNothing",
    "testMalformedRequestOrBatchLeavesPremiumAndInventoryAlone",
    "testBalanceDeficitDefersAllocationAndClaimWithoutLosingRights",
    "testWrongCollectionAmountRestoresTheOpenQuoteAndOwnerLiquidity",
    "testBothAssetsCappedAcrossStrikesAndResaleStillWorks",
    "testCapacityDistinguishesIssuanceFromTransfer",
    "testMultiFillRollsBackFirstTransferAndLiquidityIfSecondExceedsCap",
    "testUnhealthyOrClosedMarketsPermitRefundsAndFixedClaims",
    "testBlockTradingDuringSequencerDowntimeAndGrace",
    "testRecoveredNowButDownAtExpiryMustFail",
    "invariantAllIntakeAndEscrowBounded",
    "invariantEscrowBackingSupplyAndHolderRights",
    "invariantOutstandingCashEqualsEveryUnpaidClaim",
]


def snapshot_headers(chain, headers, pins=BASE):
    if int(chain, 16) != 42161 or len(headers) != len(pins):
        raise ValueError("Wrong chain or incomplete headers")
    for (number, digest), data in zip(pins, headers):
        if int(data["number"], 16) != number or data["hash"] != digest:
            raise ValueError("Mismatched Arbitrum snapshot")


def archive_check():
    # Intentionally allow only HTTPS read requests. No redirects or interpolated calldata.
    rpc = os.environ.get("ARB_ARCHIVE_RPC", "")
    url = urlsplit(rpc)
    if url.scheme != "https" or not url.hostname or url.username or url.password or url.fragment:
        raise ValueError("Supply an HTTPS Arbitrum archive endpoint in ARB_ARCHIVE_RPC")
    path = (url.path or "/") + ("?" + url.query if url.query else "")
    def read(method, params):
        if method not in ("eth_chainId", "eth_getBlockByNumber"):
            raise ValueError("Unsupported read")
        conn = http.client.HTTPSConnection(url.hostname, url.port, timeout=30)
        try:
            body = json.dumps(dict(jsonrpc="2.0", id=1, method=method, params=params))
            conn.request("POST", path, body, {"Content-Type": "application/json"})
            res = conn.getresponse()
            if res.status != 200:
                raise ValueError("Archive returned HTTP " + str(res.status))
            item = json.loads(res.read(262145))
            if item.get("id") != 1 or "error" in item or not item.get("result"):
                raise ValueError("Missing fork data")
            return item["result"]
        finally:
            conn.close()
    pins = BASE + TRANSITIONS
    snapshot_headers(read("eth_chainId", []), [read("eth_getBlockByNumber", [hex(n), False]) for n, _ in pins], pins)


def ensure_sizes(runtime, init, args):
    if not (0 < runtime <= 24576 and init > 0 and args >= 0 and init + args <= 49152):
        raise ValueError("EIP-170 or EIP-3860 size check failed")


def constructor_words(abi):
    def width(param):
        if param["type"] == "tuple":
            return sum(width(c) for c in param["components"])
        if not re.fullmatch(r"address|u?int[0-9]+|bool|bytes[0-9]+", param["type"]):
            raise ValueError("Unexpected dynamic constructor parameter")
        return 1
    constructors = [item for item in abi if item["type"] == "constructor"]
    if len(constructors) != 1:
        raise ValueError("Missing constructor")
    return sum(width(arg) for arg in constructors[0]["inputs"])


def artifacts():
    out = {}
    for name, words in (("ArbitrumPilotBook", 6), ("PilotControls", 6), ("PilotFixing", 5), ("BoundFixing", 5), ("PilotLens", 1)):
        src = "PilotFixing" if name == "BoundFixing" else name
        data = json.loads((ROOT / "out" / (src + ".sol") / (name + ".json")).read_text())
        if constructor_words(data["abi"]) != words:
            raise ValueError(f"Unexpected constructor width for {name}")
        code = bytes.fromhex(data["deployedBytecode"]["object"][2:])
        init = bytes.fromhex(data["bytecode"]["object"][2:])
        ensure_sizes(len(code), len(init), words * 32)
        out[name] = dict(runtimeBytes=len(code), creationWithArguments=len(init) + words * 32,
                         creationTemplateSha256=hashlib.sha256(init).hexdigest())
    return out


def ensure_results(text, required, minimum):
    matches = re.findall(r"^Ran \d+ test suites? in .*?: (\d+) tests? passed, 0 failed, 0 skipped \((\d+) total tests?\)",
                         text, re.MULTILINE)
    passed = re.findall(r"^\[PASS\] (\w+)\(", text, re.MULTILINE)
    if (len(matches) != 1 or matches[0] != (str(len(passed)), str(len(passed)))
            or len(passed) < minimum or not set(required).issubset(passed) or "[FAIL" in text):
        raise ValueError("Incomplete, failed, skipped or filtered Foundry run")
    return len(passed)


def payments(trace):
    clean = re.sub(r" \[[0-9.e+\-]+]", "", trace)
    fix = re.findall(r"emit Fixing\(round: (\d+), price: (\d+)\)", clean)
    rows = re.findall(r"emit Payment\(isCall: (true|false), initial: (\d+), longReceived: (\d+), shortReceived: (\d+)\)", clean)
    if fix != [("36893488147419248164", "49177970000")] or sorted(row[0] for row in rows) != ["false", "true"]:
        raise ValueError("Unexpected fixing or missing wing")
    evidence = {"round": fix[0][0], "price": int(fix[0][1])}
    for flag, total, buyer, writer in rows:
        wing = "call" if flag == "true" else "put"
        expected = (200000, 4791, 195209) if wing == "call" else (100000000, 1644060, 98355940)
        if (int(total), int(buyer), int(writer)) != expected:
            raise ValueError("Settlement disagrees with the independent payout calculation")
        evidence[wing] = dict(reserve=int(total), buyer=int(buyer), writer=int(writer))
    return evidence


def keeper_window(trace):
    clean = re.sub(r" \[[0-9.e+\-]+]", "", trace)
    matches = re.findall(r"emit KeeperWindow\(lastRejected: (\d+), firstAccepted: (\d+), round: (\d+), buyer: (\d+), writer: (\d+)\)", clean)
    if matches != [("453044904", "453044905", "18446744073710367183", "303233", "74696767")]:
        raise ValueError("Unproven confirmation boundary or incorrect holder payments")
    return dict(lastRejected=453044904, firstAccepted=453044905, round="18446744073710367183",
                buyer=303233, writer=74696767)


def late_recording(trace):
    clean = re.sub(r" \[[0-9.e+\-]+]", "", trace)
    values = re.findall(r"emit LateRecording\(round: (\d+), price: (\d+), buyer: (\d+), writer: (\d+), unpaid: (\d+)\)", clean)
    if values != [("18446744073710367183", "74696767260", "303233", "74696767", "0")]:
        raise ValueError("Expected exact same outcome after BTC migration, with no unpaid balance")
    return dict(round=values[0][0], price=int(values[0][1]), buyer=int(values[0][2]),
                writer=int(values[0][3]), remainingUSDCAtoms=int(values[0][4]))


def phase_outcomes(trace):
    clean = re.sub(r" \[[0-9.e+\-]+]", "", trace)
    matches = re.findall(r"emit PhaseOutcome\(expiry: (\d+), recorded: (true|false), round: (\d+), price: (\d+), unpaid: (\d+)\)", clean)
    expected = [
        ("1776326400", "true", "18446744073710367183", "74696767260", "0"),
        ("1776326400", "false", "18446744073710367183", "74696767260", "75000000"),
        ("1788508800", "true", "36893488147419172234", "80678832360", "0"),
    ]
    if sorted(matches) != sorted(expected):
        raise ValueError("Missing phase transition, incorrect observation or unverified unpaid amount")
    # A valid historical hint before migration is not a recorded observation.
    return [dict(expiry=int(t), recorded=ok == "true", hint=rid,
                 priceBeforeSwitchOrAtFixing=int(p), remainingUSDCAtoms=int(due))
            for t, ok, rid, p, due in expected]


def command(*args, profile="default", intensive=False):
    env = dict(os.environ, FOUNDRY_PROFILE=profile, NO_COLOR="1")
    if intensive:
        env.update(FOUNDRY_FUZZ_RUNS="20000", FOUNDRY_INVARIANT_RUNS="1024", FOUNDRY_INVARIANT_DEPTH="128")
    proc = subprocess.run(args, cwd=ROOT, env=env, text=True, capture_output=True, timeout=1800)
    if proc.returncode:
        # Never echo an authenticated endpoint or provider payload into a report.
        if profile == "arbitrum":
            failed = re.findall(r"\] (test\w+)\(", proc.stdout)
            raise RuntimeError("Archive run failed. Check RPC archive support and rerun. Cases: " + str(failed))
        raise RuntimeError((proc.stdout + proc.stderr)[-1800:])
    return proc.stdout


def identity():
    return command("git", "rev-parse", "HEAD").strip(), bool(command("git", "status", "--porcelain").strip())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--fork", action="store_true", help="Fetch Arbitrum history over HTTPS, then run in local EVM")
    parser.add_argument("--deep", action="store_true", help="20,000 fuzz runs and 1,024 sequences of depth 128")
    args = parser.parse_args()
    folder = ROOT / ".local"
    folder.mkdir(exist_ok=True)
    dest = folder / ("pilot-fork.json" if args.fork else "pilot-local.json")
    dest.unlink(missing_ok=True)
    commit, dirty = identity()
    version = command("forge", "--version").splitlines()[0]
    if "1.7.1" not in version:
        raise ValueError("Use the Foundry 1.7.1 release pinned by CI")
    report = dict(schema=1, commit=commit, dirty=dirty, tool=version, readyForMainnet=False,
                  mode="fork" if args.fork else "local", intensity="deep" if args.deep else "normal")
    print("Checking formatting, ABI and contract behavior", flush=True)
    command("forge", "fmt", "--check")
    command("forge", "fmt", "--check", "fork", "integration")
    result = command("forge", "test", "-vv", "--fuzz-seed", "0x958514", intensive=args.deep)
    report["localCases"] = ensure_results(result, CHECKS, 95)
    if args.deep:
        matches = re.findall(r"\[PASS\] (invariant\w+)\(\) \(runs: 1024, calls: 131072, reverts: 0\)", result)
        if not {case for case in CHECKS if case.startswith("invariant")}.issubset(matches):
            raise ValueError("Incomplete deep campaign")
        report["invariantCalls"] = len(matches) * 131072
    report["artifacts"] = artifacts()
    command("bash", "script/abi.sh", "--check")
    command("python3", "-B", "script/test_chainlink.py")
    command("python3", "-B", "script/test_pilot.py")
    command("python3", "-B", "script/test_review_bundle.py")
    for label in ("upstream", "arbitrum"):
        inventory = command("forge", "test", "--list", profile=label)
        if label == "arbitrum" and (set(re.findall(r"^    (test\w+)", inventory, re.M)) != set(FORK_CASES)
                                    or "integration/" in inventory):
            raise ValueError("Arbitrum replay contains unexpected cases")
    tests = command("forge", "test", "-vv", profile="upstream")
    report["upstreamCases"] = ensure_results(tests, ["testBookBaseFirst", "testBookQuoteFirst",
                                                    "testQuoteIsToken0", "testQuoteIsToken1"], 4)
    if args.fork:
        print("Checking pinned lifecycle and proxy transition blocks in a local EVM", flush=True)
        archive_check()
        trace = command("forge", "test", "--fork-url", "pilot_archive", "--fork-block-number", str(BASE[0][0]),
                        "--threads", "1", "-vvvv", profile="arbitrum")
        archive_check()
        report["forkCases"] = ensure_results(trace, FORK_CASES, len(FORK_CASES))
        report["payments"] = payments(trace)
        report["phaseOutcomes"] = phase_outcomes(trace)
        report["lateRecording"] = late_recording(trace)
        report["keeperWindow"] = keeper_window(trace)
        report["transitionBlocks"] = [dict(number=n, hash=h) for n, h in TRANSITIONS]
        report["blocks"] = [dict(number=n, hash=h) for n, h in BASE]
    if identity() != (commit, dirty):
        raise ValueError("Checkout changed during verification")
    report["finishedAt"] = datetime.datetime.now(datetime.timezone.utc).isoformat()
    with tempfile.NamedTemporaryFile(mode="w", dir=folder, delete=False) as f:
        json.dump(report, f, indent=2)
        f.write("\n")
    os.replace(f.name, dest)
    print(f"Passed {report['mode']} checks at {commit[:12]}. See .local/{dest.name}.")
    print("No transaction broadcast. This evidence does not authorize a release.")


if __name__ == "__main__":
    main()
