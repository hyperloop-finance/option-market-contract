"""Create a reviewer archive from the current public revision and a clean deep fork run.

Run inside contracts/ from a trusted source checkout. No signing, network access or
deployment. ZIP contents are deterministic for the same revision and report.
"""
import datetime as dt
import hashlib
import io
import json
import os
import tempfile
from pathlib import Path, PurePosixPath
import re
import subprocess
import tarfile
import zipfile

from pilot_check import ROOT, BASE, TRANSITIONS, CHECKS, artifacts, identity, ensure_results

PAPER = "whitepaper/Hyperloop - Term Liquidity Options - Research v1.pdf"
README = """# Hyperloop Option Market · fork review

**Fork only. Funds disabled.** Independent review has not been completed. Nothing in this package authorizes a release. The April BTC/USD transition leaves a synthetic 75 USDC reserve unpaid in the previous-rule control. The new bound-source test pays both holders after the same switch.

Start with [the audit brief](contracts/AUDIT.md), [the term specification](contracts/PILOT.md), [the exchange specification](contracts/EXCHANGE.md) and [the original put paper](whitepaper/Hyperloop%20-%20Term%20Liquidity%20Options%20-%20Research%20v1.pdf). The covered call is a separate rule in the code. No real limits or multisig have been selected.

- [Manifest](manifest.json) lists the exact public source revision, compiler, primary dependency set and included files. Support code is included to allow the entire local Solidity suite to run.
- [Fork report](evidence/pilot-fork.json) contains the creation template hashes and a deliberately retained blocked-payment result. Review it even when the regression tests are green.
- [Local coverage](evidence/coverage.json) identifies approximate unhit source locations in the modules proposed for review. Instrumentation and fork execution use separate builds.
- [SHA256SUMS](SHA256SUMS) checks contents after extraction. Validate the ZIP against the digest in the handoff separately. A checksum does not authenticate its author.
- The exported exchange guide points to the original public testnet documentation on GitHub at the exact revision. All Solidity files are byte-for-byte copies of Git blobs.
- This archive excludes private services, RPC credentials, signing and deployment scripts, generated caches and external bytecode. Independent reproduction of the full report uses the source checkout in the audit brief.

From the extracted root with Foundry 1.7.1 and solc 0.8.28 installed, use the following commands. The upstream and archive suites have additional prerequisites in the audit brief.

```sh
shasum -a 256 -c SHA256SUMS
cd contracts
forge fmt --check
forge test --offline -vv --fuzz-seed 0x958514
bash script/abi.sh --check
```
"""
EXACT = {
    PAPER,
    "contracts/AUDIT.md",
    "contracts/PILOT.md",
    "contracts/EXCHANGE.md",
    "contracts/foundry.toml",
    "contracts/integration/uniswap.py",
    "contracts/script/abi.sh",
}
SOLC = "0.8.28+commit.7893614a"
TARGETS = ("ArbitrumPilotBook", "PilotLens")


def allowed(path):
    return path in EXACT or bool(
        re.fullmatch(
            r"contracts/(?:(?:src|test|integration|fork)/(?:[A-Za-z0-9_]+/)*[A-Za-z0-9_]+(?:\.t)?\.sol|abi/[A-Za-z0-9_]+\.json)",
            path,
        )
    )


def sha(data):
    return hashlib.sha256(data).hexdigest()


def dump(row):
    return (json.dumps(row, indent=2, sort_keys=True) + "\n").encode()


def pack(files):
    entries = dict(files)
    for name in entries:
        path = PurePosixPath(name)
        if (
            not name
            or name == "SHA256SUMS"
            or path.is_absolute()
            or ".." in path.parts
            or str(path) != name
            or "\\" in name
            or not name.isprintable()
        ):
            raise ValueError("Invalid archive name")
    entries["SHA256SUMS"] = "".join(f"{sha(entries[n])}  {n}\n" for n in sorted(entries)).encode()
    data = io.BytesIO()
    with zipfile.ZipFile(data, "w") as archive:
        for name in sorted(entries):
            info = zipfile.ZipInfo(name, date_time=(1980, 1, 1, 0, 0, 0))
            info.create_system = 3
            info.external_attr = 0o100644 << 16
            archive.writestr(info, entries[name])
    return data.getvalue()


def git_files(revision):
    data = subprocess.check_output(
        ["git", "archive", "--format=tar", revision, "contracts", "whitepaper"],
        cwd=ROOT.parent,
    )
    files = {}
    with tarfile.open(fileobj=io.BytesIO(data)) as archive:
        for row in archive:
            if not allowed(row.name):
                continue
            if not row.isreg() or row.name in files:
                raise ValueError("Expected unique regular Git files")
            files[row.name] = archive.extractfile(row).read()
    if not EXACT.issubset(files):
        raise ValueError("Missing source, specification or runner")
    return files


def scope(files):
    # Use compiler dependency metadata. A file being present for a regression
    # test does not make its unrelated production implementation part of the pilot.
    result = {}
    for target in TARGETS:
        file = ROOT / "out" / (target + ".sol") / (target + ".json")
        meta = json.loads(file.read_text())["metadata"]
        settings = meta["settings"]
        if not (
            meta["compiler"]["version"] == SOLC
            and settings["evmVersion"] == "cancun"
            and settings["viaIR"] is True
            and settings["optimizer"] == dict(enabled=True, runs=400)
            and settings["metadata"]["bytecodeHash"] == "none"
            and settings["compilationTarget"] == {"src/pilot/" + target + ".sol": target}
        ):
            raise ValueError("Compiler or entry point differs from the reviewed configuration")
        for path, source in meta["sources"].items():
            name = "contracts/" + path
            if name not in files or not path.startswith("src/"):
                raise ValueError("Missing compiler input")
            digest = subprocess.check_output(
                ["cast", "keccak", "0x" + files[name].hex()], text=True
            ).strip()
            if digest != source["keccak256"]:
                raise ValueError("Compiler metadata differs from Git at " + name)
            result[name] = dict(
                lines=len(files[name].splitlines()), keccak256=digest, sha256=sha(files[name])
            )
    if len(result) != 20:
        raise ValueError("Dependency scope changed. Review the handoff first.")
    return result


def expected(revision, templates):
    def blocks(pins):
        return [dict(number=n, hash=h) for n, h in pins]

    def case(t, recorded, rid, p, remaining=0):
        return dict(
            expiry=t,
            recorded=recorded,
            hint=str(rid),
            priceBeforeSwitchOrAtFixing=p,
            remainingUSDCAtoms=remaining,
        )

    return dict(
        schema=1,
        commit=revision,
        dirty=False,
        readyForMainnet=False,
        mode="fork",
        intensity="deep",
        tool="forge Version: 1.7.1",
        localCases=95,
        upstreamCases=4,
        forkCases=8,
        invariantCalls=393216,
        blocks=blocks(BASE),
        transitionBlocks=blocks(TRANSITIONS),
        payments=dict(
            round="36893488147419248164",
            price=49177970000,
            put=dict(reserve=100000000, buyer=1644060, writer=98355940),
            call=dict(reserve=200000, buyer=4791, writer=195209),
        ),
        keeperWindow=dict(
            lastRejected=453044904,
            firstAccepted=453044905,
            round="18446744073710367183",
            buyer=303233,
            writer=74696767,
        ),
        lateRecording=dict(round="18446744073710367183", price=74696767260, buyer=303233, writer=74696767, remainingUSDCAtoms=0),
        phaseOutcomes=[
            case(1776326400, True, 18446744073710367183, 74696767260),
            case(1776326400, False, 18446744073710367183, 74696767260, 75000000),
            case(1788508800, True, 36893488147419172234, 80678832360),
        ],
        artifacts=templates,
    )


def verify(doc, revision, templates):
    safe = expected(revision, templates)
    timestamp = doc.get("finishedAt", "")
    if not re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,6})?\+00:00", timestamp):
        raise ValueError("Missing UTC completion timestamp")
    dt.datetime.fromisoformat(timestamp)
    safe["finishedAt"] = timestamp
    # Exact schema and values. Do not forward arbitrary JSON or local paths.
    if dump(safe) != dump(doc):
        raise ValueError("Proof is incomplete or inconsistent with the acceptance criteria")


def parse_coverage(raw, expected_files):
    fields = {"lines": "L", "functions": "FN", "branches": "BR"}
    totals = {kind: dict(hit=0, found=0) for kind in fields}
    files = {}
    for record in raw.split("end_of_record"):
        path = re.search(r"^SF:(.+)$", record, re.M)
        if not path:
            continue
        name = "contracts/" + path[1]
        if name not in expected_files:
            continue
        if name in files:
            raise ValueError("Duplicate coverage input")
        nums = re.findall(r"^(LF|LH|BRF|BRH|FNF|FNH):(\d+)$", record, re.M)
        if len(nums) != 6 or len(dict(nums)) != 6:
            raise ValueError("Incomplete counter set")
        values = {k: int(v) for k, v in nums}
        row = dict(
            unhitLines=[int(x) for x in re.findall(r"^DA:(\d+),0$", record, re.M)],
            unhitBranches=[int(x) for x in re.findall(r"^BRDA:(\d+),\d+,\d+,(?:-|0)$", record, re.M)],
            unhitFunctions=re.findall(r"^FNDA:0,(.+)$", record, re.M),
        )
        for kind, code in fields.items():
            total, hit = values[code + "F"], values[code + "H"]
            if hit > total or total - hit != len(row["unhit" + kind.capitalize()]):
                raise ValueError("Inconsistent coverage totals")
            row[kind] = dict(hit=hit, found=total)
            totals[kind]["hit"] += hit
            totals[kind]["found"] += total
        files[name] = row
    if set(files) != expected_files:
        raise ValueError("Missing instrumented contracts")
    return dict(
        profile="default",
        instrumentation="forge coverage --ir-minimum",
        seed="0x958514",
        limitation="Local suite only. Instrumented locations are approximate. No fork or external contracts.",
        totals=totals,
        files=files,
    )


def coverage(files, sources):
    # Measure the exact exported source in a separate tree so instrumentation
    # cannot replace the optimized bytecode artifacts used for the report.
    excluded = {
        name
        for name in sources
        if "/interfaces/" in name or name.endswith(("/BookTypes.sol", "/ArbitrumOne.sol"))
    }
    executable = set(sources) - excluded
    if len(executable) != 12:
        raise ValueError("Review the instrumented input list")
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        for path, payload in files.items():
            if path.startswith("contracts/") and (
                path.endswith(".sol") or path == "contracts/foundry.toml"
            ):
                (root / path).parent.mkdir(parents=True, exist_ok=True)
                (root / path).write_bytes(payload)
        env = {k: os.environ[k] for k in ("HOME", "PATH", "USER", "LANG", "TMPDIR") if k in os.environ}
        output = subprocess.check_output(
            [
                "forge",
                "coverage",
                "--offline",
                "--ir-minimum",
                "--exclude-tests",
                "--threads",
                "1",
                "--fuzz-seed",
                "0x958514",
                "--report",
                "lcov",
                "--report-file",
                "local.lcov",
            ],
            env=dict(env, NO_COLOR="1", FOUNDRY_OFFLINE="true"),
            cwd=root / "contracts",
            text=True,
            timeout=900,
        )
        ensure_results(output, CHECKS, 95)
        return parse_coverage((root / "contracts/local.lcov").read_text(), executable)


def main():
    revision, dirty = identity()
    if dirty or not re.fullmatch("[0-9a-f]{40}", revision):
        raise ValueError("Export from a clean public checkout")
    dest = ROOT / ".local"
    proof = json.loads((dest / "pilot-fork.json").read_text())
    verify(proof, revision, artifacts())
    files = git_files(revision)
    sources = scope(files)
    # Keep historical deployment records out of the pilot archive while
    # preserving the three references from the older exchange guide.
    base = f"https://github.com/hyperloop-finance/option-market-contract/blob/{revision}/"
    guide = files["contracts/EXCHANGE.md"].decode()
    for old, new in (
        ("CHAINLINK.md", "contracts/CHAINLINK.md"),
        ("README.md", "contracts/README.md"),
        ("../README.md", "README.md"),
    ):
        guide = guide.replace(f"]({old})", f"]({base}{new})")
    files["contracts/EXCHANGE.md"] = guide.encode()
    files["README.md"] = README.encode()
    files["evidence/pilot-fork.json"] = dump(proof)
    files["evidence/coverage.json"] = dump(coverage(files, sources))
    files["manifest.json"] = dump(
        dict(
            status="FORK_ONLY",
            fundedRelease=False,
            independentReview=False,
            revision=revision,
            repository="https://github.com/hyperloop-finance/option-market-contract",
            entryPoints=TARGETS,
            compiler=SOLC,
            evm="cancun",
            viaIR=True,
            optimizerRuns=400,
            bytecodeHash="none",
            reviewScope=sources,
            sourceLines=sum(row["lines"] for row in sources.values()),
            files={name: sha(body) for name, body in files.items()},
        )
    )
    blob = pack(files)
    if identity() != (revision, False):
        raise ValueError("Checkout changed during export")
    target = dest / ("hyperloop-option-review-" + revision[:12] + ".zip")
    target.write_bytes(blob)
    print(f"{sha(blob)}  {target.name}")
    print(f"{len(sources)} Solidity inputs in scope. Read contracts/AUDIT.md before reviewing.")


if __name__ == "__main__":
    main()
