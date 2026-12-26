"""Fail a branch check if the Swift database missed our code or found alerts."""
import json
import sys
from pathlib import Path
from zipfile import ZipFile


def verify(configuration, database, reports):
    required = {
        "SecureCom/SecureComApp.swift", "SecureCom/ContentView.swift",
        "SecureCom/DeviceIdentity.swift", "SecureCom/CallModel.swift", "SecureCom/CallAudio.swift",
    }
    required.update(str(source) for source in Path("SecureCom").rglob("*.swift"))
    if configuration == "debug":
        required.update({"SecureCom/Diagnostics.swift", "SecureCom/DiagnosticTransfer.swift"})
    elif configuration == "release":
        required.update({"SecureCom/ReleaseCallView.swift", "SecureMedia/Approval/ApprovalV3.swift",
                         "SecureMedia/Session/ProtectedAudioCall.swift"})
        required.update(str(source) for source in Path("SecureMedia").rglob("*.swift"))
    else:
        raise ValueError("Expected debug or release")

    # A nonempty database alone could consist entirely of dependency sources.
    with ZipFile(Path(database) / "src.zip") as archive:
        files = {name.lstrip("/") for name in archive.namelist()}
    missing = [source for source in sorted(required)
               if not any(name == source or name.endswith("/" + source) for name in files)]
    if missing:
        raise SystemExit(f"Missing Swift sources in CodeQL database: {', '.join(missing)}")

    runs = [run for report in Path(reports).glob("*.sarif")
            for run in json.loads(report.read_text())["runs"]]
    if not runs or any(run["tool"]["driver"]["name"] != "CodeQL" or
                       not isinstance(run.get("results"), list) for run in runs):
        raise SystemExit("Expected a CodeQL SARIF report with results")
    if any(not invocation["executionSuccessful"] for run in runs for invocation in run.get("invocations", [])):
        raise SystemExit("CodeQL reported an unsuccessful analysis")
    alerts = sum(len(run["results"]) for run in runs)
    print(f"Swift {configuration}: verified {len(required)} required source files. Alerts: {alerts}.")
    if alerts:
        # Actions is the only report while default setup prevents CodeQL uploads.
        # Keep rule IDs and locations visible without logging source snippets.
        for run in runs:
            for result in run["results"]:
                first = next(iter(result.get("locations", [])), {})
                location = first.get("physicalLocation", {})
                print("Swift finding", json.dumps({
                    "rule": result.get("ruleId"),
                    "file": location.get("artifactLocation", {}).get("uri"),
                    "line": location.get("region", {}).get("startLine"),
                }))
        raise SystemExit("Review the Swift CodeQL findings before proceeding.")


if __name__ == "__main__":
    verify(*sys.argv[1:])
