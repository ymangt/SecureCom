"""Prepare the reviewed private distribution and verify what Xcode actually embeds."""
import argparse
from hashlib import sha256
from io import BytesIO
import os
import plistlib
import re
from pathlib import Path
import runpy
import stat
import subprocess
from tempfile import TemporaryDirectory
from zipfile import ZipFile

ROOT = Path(__file__).resolve().parents[1]
PACKAGE = ROOT / "Vendor/ProtectedApp"
DIST = PACKAGE / "Distribution"
CHECK = runpy.run_path(str(ROOT / "scripts/verify-protected-release.py"))
PINS = CHECK["PINS"]
NAMES = ("SecureMedia", "LiveKitWebRTC", "RustLiveKitFFI")
FORBIDDEN = CHECK["FORBIDDEN"] + (b"SC_PEER_FIXTURE", b"SSLKEYLOGFILE", b"sc_compare_exporters",
                                  b"scInstallProtection:perform:ticket:", b"PeerVerificationUITests",
                                  b"SC_FIXTURE", b"SC_TEST_SUITE", b"SC_ROLE", b"SC_SDK_PROBES",
                                  b"SC_INITIAL_AUDIO", b"SC_AUDIO_CASE", b"SC_AUDIO_SIDE",
                                  b"SC_ALLOW_LOCAL_MICROPHONE", b"SimulatorMicrophoneTests",
                                  b"-----BEGIN PRIVATE KEY-----", b"-----BEGIN EC PRIVATE KEY-----")
MACH = {bytes.fromhex(s) for s in ("feedface", "feedfacf", "cefaedfe", "cffaedfe", "cafebabe", "bebafeca",
                                  "cafebabf", "bfbafeca")}


def require(ok, reason):
    if not ok:
        raise SystemExit("Protected app check failed for " + reason)


def application_boundary(folder):
    # Phase 3.1 has an explicit preflight and an internal Join. Only the
    # hosted XCTest can invoke either. Reject additional references, including
    # SwiftUI actions, even in a build where the optimizer removes the symbol.
    allowed = {
        "requestRecordPermission": ["InitialAudio.swift"],
        "requestMicrophoneAccess": ["CallModel.swift"],
        "joinAudio": ["CallAttemptDriver.swift", "CallModel.swift", "CallModel.swift"],
        "microphoneCall": ["CallHandshake.swift"],
    }
    uses = {name: [] for name in allowed}
    names = re.compile(r"\b(?:" + "|".join(allowed) + r")\b")
    for path in sorted(folder.rglob("*.swift")):
        for name in names.findall(path.read_text()):
            uses[name].append(str(path.relative_to(folder)))
    require(uses == allowed, "initial audio entry points")


def distribution(folder):
    require(folder.is_dir() and not folder.is_symlink(), "missing distribution. Run scripts/protected-app.py prepare")
    entries = []
    for item in sorted(folder.rglob("*"), key=str):
        require(not item.is_symlink(), "distribution link")
        if item.is_dir():
            continue
        binary = item.parent.name == item.name + ".framework"
        require(item.is_file() and bool(item.stat().st_mode & stat.S_IXUSR) == binary, "file or executable mode")
        entries.append(f"{CHECK['digest'](item)}  ./{item.relative_to(folder)}\n")
    require(sha256("".join(entries).encode()).hexdigest() == PINS["distributionSHA256"], "distribution inventory")


def references(digest, archive, guide):
    """Check public references even on CI runners without the private ZIP."""
    require(isinstance(digest, str) and re.fullmatch(r"[0-9a-f]{64}", digest), "distribution manifest")
    name = f"SecureMedia-v0.5-{digest[:12]}.zip"
    row = re.fullmatch(r"([0-9a-f]{64})  " + re.escape(name) + r"\n?", archive)
    require(row, "archive checksum or name")
    label = "**Current SecureMedia distribution**"
    current = [line for line in guide.splitlines() if line.startswith(label)]
    require(current == [f"{label} `{digest[:12]}`"], "current distribution in the protected audio guide")
    return row[1]


def archive_digest():
    return references(PINS["distributionSHA256"], (PACKAGE / "archive.sha256").read_text(),
                      (ROOT / "docs/protected-audio.md").read_text())


def prepare(archive):
    # Compare the archive before parsing names or extracting any data. The
    # independent digest of the contents binds it to the approved SDK recipe.
    data = archive.read_bytes()
    require(sha256(data).hexdigest() == archive_digest(), "archive digest")
    if DIST.exists() or DIST.is_symlink():
        distribution(DIST)
        return
    with TemporaryDirectory(prefix=".stage-", dir=PACKAGE) as stage, ZipFile(BytesIO(data)) as bundle:
        for entry in bundle.infolist():
            parts = Path(entry.filename).parts
            require(parts and parts[0] == "Distribution" and ".." not in parts
                    and entry.external_attr >> 16 in (stat.S_IFREG | 0o644, stat.S_IFREG | 0o755), "archive entry")
            output = Path(bundle.extract(entry, stage))
            output.chmod(entry.external_attr >> 16 & 0o700)
        folder = Path(stage) / "Distribution"
        distribution(folder)
        folder.rename(DIST)


def canonical(binary, target):
    # Only private comparison copies are signed here. Xcode signing changes
    # the signature command and __LINKEDIT size. Re-signing both with one
    # ad hoc identity also normalizes those fields on universal binaries.
    target.write_bytes(binary.read_bytes())
    target.chmod(0o700)
    code = "/usr/bin/codesign"
    if subprocess.run([code, "--display", target], stderr=subprocess.DEVNULL).returncode == 0:
        subprocess.run([code, "--remove-signature", target], check=True)
    subprocess.run(["/usr/bin/codesign", "-f", "-s", "-", "--timestamp=none",
                    "-i", "com.ymangt.SecureCom.compare", target], check=True, stderr=subprocess.PIPE)
    return CHECK["digest"](target)


def dependencies(binary):
    lines = subprocess.check_output(["/usr/bin/otool", "-arch", "arm64", "-L", binary], text=True).splitlines()[1:]
    return {line.strip().split(" (")[0] for line in lines
            if not line.strip().startswith(("/System/Library/", "/usr/lib/"))}


def embedded(app, sdk):
    frameworks = app / "Frameworks"
    expected = {frameworks / (n + ".framework") for n in NAMES}
    require(app.is_dir() and not app.is_symlink() and frameworks.is_dir() and not frameworks.is_symlink()
            and set(app.rglob("*.framework")) == expected and all(p.is_dir() for p in expected),
            "framework set")
    debug = app / "SecureCom.debug.dylib"
    main = app / "SecureCom"
    preview = app / "__preview.dylib"
    images = {main, *(frameworks / (n + ".framework") / n for n in NAMES)}
    if debug.exists():
        images.add(debug)
        if preview.exists():
            images.add(preview)
    require(all(p.is_file() for p in images), "runtime images")
    info = plistlib.loads((app / "Info.plist").read_bytes())
    require(info["CFBundleExecutable"] == main.name and info["MinimumOSVersion"] == "27.0" and
            info["DTPlatformName"] == sdk, "app metadata")
    platform = "IOSSIMULATOR" if sdk == "iphonesimulator" else "IOS"
    for binary in images - {p / p.stem for p in expected}:
        require(subprocess.check_output(["/usr/bin/lipo", "-archs", binary], text=True).strip() == "arm64",
                "app architecture")
        build = subprocess.check_output(["/usr/bin/xcrun", "vtool", "-show-build", binary], text=True)
        require([line.split() for line in build.splitlines() if line.strip().startswith(("platform ", "minos "))]
                == [["platform", platform], ["minos", "27.0"]], "app platform")
    for notice in CHECK["NOTICES"]:
        target = app / notice
        require(target.is_file() and not target.is_symlink() and
                target.read_bytes() == (DIST / "Notices" / notice).read_bytes(), "notice")
    for item in app.rglob("*"):
        require(not item.is_symlink(), "bundle link")
        if not item.is_file():
            continue
        data = item.read_bytes()
        require(not any(marker in data for marker in FORBIDDEN), "fixture or key logging")
        require((data[:4] in MACH) == (item in images), "unexpected executable")
        if item.name in ("LiveKitWebRTC", "SecureMedia"):
            require(CHECK["INSTALL"] in data and CHECK["ATTACH"] in data, "protected registration")
        if item.name == "SecureMedia":
            CHECK["audio_only"](data)
            require(b"DisabledLogger" in data and b"OSLogger" not in data, "SDK logging")
            require(all(x in data for x in (b"SCProtectedGate", b"securecom-call/3", b"X25519MLKEM768",
                    b"SecureCom SFrame media v3", b"SecureCom SFrame tracks v3")), "protected profile")

    api = "@rpath/SecureMedia.framework/SecureMedia"
    image = debug if debug.exists() else main
    if debug.exists():
        require(dependencies(main) == {"@rpath/SecureCom.debug.dylib"} and
                (not preview.exists() or dependencies(preview) == dependencies(main)), "app launcher linkage")
    app_data = image.read_bytes()
    require(all(s in app_data for s in (b"Peer acceptance verified", b"Microphone off", b"Audio unavailable")) and
            not any(s in app_data for s in (b"Join Audio", b"prepare-microphone", b"setMicrophoneEnabled",
                                              b"AVAudioEngine", b"LiveKitSwift")),
            "approval-only controls")
    symbols = subprocess.check_output(["/usr/bin/nm", "-arch", "arm64", "-gu", image])
    owners = [s for s in symbols.splitlines() if b"ProtectedAudioCall" in s]
    require(0 < len(owners) < 256, "protected microphone owner")
    imports = subprocess.check_output(["/usr/bin/xcrun", "swift-demangle", "--compact", *owners],
                                      stdin=subprocess.DEVNULL, timeout=20)
    require(b"SecureMedia.ProtectedAudioCall.microphoneCall()" in imports and
            b"SecureMedia.ProtectedAudioCall.Output.systemInputRunning.getter" in imports and
            b"SecureMedia.ProtectedAudioCall.__allocating_init(" not in imports,
            "protected microphone owner")
    require(dependencies(image) == ({api, "@rpath/SecureCom.debug.dylib"} if debug.exists() else {api}),
            "direct app linkage")
    with TemporaryDirectory(prefix="sc-embed-") as work:
        for name in NAMES:
            variant = "ios-arm64"
            if sdk == "iphonesimulator":
                variant += "_x86_64-simulator" if name == "RustLiveKitFFI" else "-simulator"
            deployed = frameworks / (name + ".framework")
            reviewed = DIST / (name + ".xcframework") / variant / deployed.name
            for resource in ("Info.plist", "PrivacyInfo.xcprivacy"):
                file = deployed / resource
                require(file.is_file() and file.read_bytes() == (reviewed / resource).read_bytes(),
                        name + " " + resource)
            if name == "SecureMedia":
                require(dependencies(deployed / name) == {f"@rpath/{n}.framework/{n}" for n in NAMES},
                        "protected runtime dependencies")
            require(canonical(reviewed / name, Path(work) / "reference")
                    == canonical(deployed / name, Path(work) / "embedded"), name + " binary")


if __name__ == "__main__":
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("prepare").add_argument("zip", type=Path)
    commands.add_parser("check")
    verify = commands.add_parser("embedded")
    verify.add_argument("app", type=Path)
    verify.add_argument("sdk", choices=("iphoneos", "iphonesimulator"))
    args = parser.parse_args()
    CHECK["inputs"]()
    application_boundary(ROOT / "SecureCom")
    if args.command == "prepare":
        prepare(args.zip)
    else:
        archive_digest()
    distribution(DIST)
    if args.command == "embedded":
        embedded(args.app, args.sdk)
    print("Verified SecureMedia " + PINS["distributionSHA256"])
