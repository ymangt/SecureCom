"""Inventory XCTest results without copying private logs into the Actions console."""
from pathlib import Path
import json
import re
import shutil
import sys

ROOT = Path(__file__).resolve().parents[1]
OPT_IN = {
    "DeviceHubTests.testEnrolledPairThroughDiagnostics",
    "HighlightsTests.testSelectedLocalReportsReadOnly",
    "LibraryTests.testBackendButtonsAndTestLifetime",
    "LibraryTests.testHistoricAndCurrentReports",
    "LibraryTests.testSelectedPerformanceComparisonsReadOnly",
    "LibraryTests.testUIStartAndStopThroughHelper",
}
SUITES = {
    "mac": ("DiagnosticsMacTests", "DiagnosticsMac/Tests", 30),
    "app": ("SecureComTests", "SecureComTests", 42),
    "ui": ("SecureComSmokeTests", "scripts", 3),
    "peer": ("PeerTLSInteropTests", "PeerTLSInteropTests", 26),
    "frame": ("FrameInteropTests", "FrameInteropTests", 7),
}
PUBLIC_TESTS = ("ApprovalAuthorization", "CallAttemptDriver", "Pairing", "PeerVerification",
                "ServiceCodec", "ServiceTransport")
PUBLIC_SOURCES = (
    "ApprovalAuthorization", "BuildPolicy", "CallDeployment", "CallState", "CallTrace", "CallStyle",
    "DeploymentPolicy", "DeviceIdentity", "Diagnostics", "DiagnosticTransfer", "OrderedRelay",
    "PeerVerification", "PeerVerificationView", "ServiceCodec", "ServiceJSON", "ServiceRecords",
    "ServiceTransport", "ServiceView", "VerifiedPeerStore",
)
RESULT = re.compile(r"^Test Case '-\[(\w+)\.(\w+) (\w+)\]' (passed|failed|skipped) ", re.M)


def inventory(suite):
    module, directory, count = SUITES[suite]
    base = ROOT / directory
    if suite == "app":
        files = [base / f"{name}Tests.swift" for name in PUBLIC_TESTS]
    elif suite == "ui":
        files = [base / "peer-verification-ui.swift"]
    else:
        files = sorted(base.glob("*Tests.swift"))
    tests = {}
    for path in files:
        source = path.read_text()
        classes = re.findall(r"\bclass (\w+): XCTestCase\b", source)
        classname = "PeerVerificationUITests" if suite == "ui" else path.stem
        if classes != [classname]:
            raise ValueError(f"Review test classes in {path.name}")
        for name in re.findall(r"\bfunc (test\w+)\(\)", source):
            key = f"{classname}.{name}"
            if key in tests:
                raise ValueError(f"Duplicate test in {path.name}")
            tests[key] = "skipped" if suite == "mac" and key in OPT_IN else "passed"
    if len(tests) != count or (suite == "mac" and not OPT_IN.issubset(tests)):
        raise ValueError(f"Review {module} selection. Expected {count} cases")
    return module, tests


def verify(suite, log):
    groups = ("app", "ui") if suite == "app" else (suite,)
    expected = {}
    for group in groups:
        module, tests = inventory(group)
        expected.update({f"{module}.{key}": outcome for key, outcome in tests.items()})
    actual = {}
    for target, name, method, outcome in RESULT.findall(log):
        key = f"{target}.{name}.{method}"
        if key not in expected or key in actual:
            raise ValueError(f"Unexpected or duplicate {suite} result")
        actual[key] = outcome
    if actual != expected:
        missing = sorted(key for key in expected if actual.get(key) != expected[key])
        raise ValueError("Missing or unexpected outcome for " + ", ".join(missing))
    passed = sum(state == "passed" for state in actual.values())
    return f"{suite} matched {passed} passed and {len(actual) - passed} opt-in exclusions"


def stage_project(dest, app):
    # Project a disposable test host or the two independent interoperability
    # targets. Keep the actual Xcode settings and never resolve private packages.
    original = ROOT / "SecureCom.xcodeproj"
    file = "project.xcproj"
    # Xcode permits trailing commas in this project's JSON.
    text = re.sub(r",\s*([}\]])", r"\1", (original / file).read_text())
    project = json.loads(text)
    names = ({"SecureCom", "SecureComTests", "SecureComSmokeTests"} if app
             else {SUITES[key][0] for key in ("peer", "frame")})
    project["packages"] = []
    project["targets"] = [t for t in project["targets"] if t["name"] in names]
    if {t["name"] for t in project["targets"]} != names:
        raise ValueError("Missing public test target")
    if app:
        host, = [t for t in project["targets"] if t["name"] == "SecureCom"]
        host["dependencies"] = []
        host["package-product-members"] = []
        for target in project["targets"]:
            settings = target["build-settings"]
            settings["PRODUCT_BUNDLE_IDENTIFIER"] = settings["PRODUCT_BUNDLE_IDENTIFIER"].replace(
                "com.ymangt.SecureCom", "com.ymangt.PairingFixture")
    products, = [f for f in project["files"] if f.get("name") == "Products"]
    paths = {t["product"].replace("Products/", "<PRODUCTS>/") for t in project["targets"]}
    products["children"] = [c for c in products["children"] if c["path"] in paths]
    project["files"] = [f for f in project["files"]
                        if set(f.get("target-membership", [])) & names and
                        not f["path"].startswith("Vendor/")] + [products]
    out = dest / original.name
    schemes = Path("xcshareddata/xcschemes")
    (out / schemes).mkdir(parents=True)
    (out / file).write_text(json.dumps(project))
    for name in (["SecureComChecks"] if app else names):
        shutil.copyfile(original / schemes / f"{name}.xcscheme", out / schemes / f"{name}.xcscheme")
    if app:
        for name in names:
            (dest / name).mkdir()
        for name in PUBLIC_SOURCES:
            shutil.copy(ROOT / "SecureCom" / f"{name}.swift", dest / "SecureCom")
        for name in PUBLIC_TESTS:
            shutil.copy(ROOT / "SecureComTests" / f"{name}Tests.swift", dest / "SecureComTests")
        for name in ("SecureCom-Info.plist", "SecureCom-Simulator-Info.plist"):
            shutil.copy(ROOT / name, dest)
        shutil.copytree(ROOT / "SecureCom/Assets.xcassets", dest / "SecureCom/Assets.xcassets")
        shutil.copyfile(ROOT / "scripts/peer-verification-host.swift", dest / "SecureCom/SecureComApp.swift")
        shutil.copyfile(ROOT / "scripts/peer-verification-ui.swift", dest / "SecureComSmokeTests/PeerVerificationUITests.swift")
        return
    for name in names:
        shutil.copytree(ROOT / name, dest / name)
    for part in ("Approval", "TLS"):
        shutil.copytree(ROOT / "SecureMedia" / part, dest / "SecureMedia" / part)


if __name__ == "__main__":
    job, path = sys.argv[1:]
    if job in ("stage-interop", "stage-app"):
        stage_project(Path(path), app=job == "stage-app")
    else:
        print(verify(job, Path(path).read_text(errors="replace")))
