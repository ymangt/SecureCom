"""Exercise release checks using private, disposable copies of the product."""
from io import BytesIO
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory
from zipfile import ZipFile

SCRIPTS = Path(__file__).resolve().parent
ARCHIVER = runpy.run_path(str(SCRIPTS/"archive-protected-call.py"))
VERIFY = SCRIPTS/"verify-protected-release.py"


def expect_rejection(reason, check):
    try:
        check()
    except SystemExit as error:
        if str(error) != reason:
            raise
        print("Rejected", reason)
        return
    raise AssertionError("Accepted modified input for "+reason)


def verify(root, reason="", duplicate=False):
    proc = subprocess.run([sys.executable, "-B", VERIFY, root, *([root] if duplicate else [])],
                          capture_output=True, text=True)
    if not reason:
        proc.check_returncode()
        print("Verified intact distribution")
    elif proc.returncode != 1 or proc.stderr.strip() != "Protected package verification failed for "+reason:
        raise AssertionError("Expected failure for "+reason)
    else:
        print("Rejected", reason)


def test(work, archive, tmp):
    # Only read original files. The verifier uses rtc for a byte comparison.
    root = tmp/"shipment"
    root.mkdir()
    (tmp/"rtc").symlink_to(work/"rtc", target_is_directory=True)
    out = root/"Distribution"
    shutil.copytree(work/"shipment/Distribution", out)
    for pattern in ("contents.sha256", "*.linkmap", "consumer-*"):
        for file in (work/"shipment").glob(pattern):
            shutil.copy2(file, root/file.name)
    verify(tmp)
    verify(tmp, "distinct package roots", duplicate=True)
    rtc = out/"LiveKitWebRTC.xcframework"
    absent = root/"missing"
    rtc.rename(absent)
    verify(tmp, "missing LiveKitWebRTC")
    absent.rename(rtc)
    stock = (work/"SourcePackages/artifacts/webrtc-xcframework/LiveKitWebRTC/"
             "LiveKitWebRTC.xcframework/ios-arm64/LiveKitWebRTC.framework")
    duplicate = out/stock.name
    shutil.copytree(stock, duplicate)
    verify(tmp, "top level")
    shutil.rmtree(duplicate)
    notice = out/"Notices/SFrame.txt"
    notice.chmod(0o600)
    absent = root/"missing"
    notice.rename(absent)
    verify(tmp, "third-party notices")
    absent.rename(notice)
    extra = out/"SecureMedia.xcframework/extra"
    extra.write_bytes(b"unrelated")
    verify(tmp, "complete inventory")
    extra.unlink()
    extra.symlink_to(notice)
    verify(tmp, "unexpected symlink")
    extra.unlink()

    def corrupt(path, payload, reason):
        before = path.read_bytes()
        path.write_bytes(before+payload)
        verify(tmp, reason)
        path.write_bytes(before)

    corrupt(notice, b"fixtureSDKEvent", "fixture isolation")
    corrupt(notice, b"/Users/Fixture", "host path")
    corrupt(root/"contents.sha256", b"invalid", "complete inventory")
    corrupt(root/"iphoneos.linkmap", b"_sc_fixture_observe", "unexpected linked component")
    binary = out/"SecureMedia.xcframework/ios-arm64/SecureMedia.framework/SecureMedia"
    binary.chmod(0o700)
    corrupt(binary, b"changed", "SecureMedia binary")
    corrupt(binary, b"fixtureSDKEvent", "fixture isolation")
    corrupt(binary, b"fixtureBeforeWatch", "fixture isolation")
    corrupt(binary, b"fixturePreflight", "fixture isolation")
    corrupt(binary, b"supportedMultiCamDeviceSets", "camera discovery isolation")
    simulated = out/"SecureMedia.xcframework/ios-arm64-simulator/SecureMedia.framework/SecureMedia"
    original = binary.read_bytes()
    binary.write_bytes(simulated.read_bytes())
    verify(tmp, "SecureMedia binary")
    binary.write_bytes(original)
    for name, path in (("SecureMedia",binary), ("LiveKitWebRTC",rtc/"ios-arm64/LiveKitWebRTC.framework/LiveKitWebRTC")):
        original = path.read_bytes()
        path.chmod(0o700)
        for marker in (b"scInstallProtection:perform:prepare:transform:ticket:", b"scBindReceiver:ticket:trailer:"):
            assert marker in original
            path.write_bytes(original.replace(marker,b"_"*len(marker)))
            verify(tmp, name+" mandatory registration")
        path.write_bytes(original)
    dev = root/"consumer-iphoneos"
    dev.rename(absent)
    shutil.copy2(root/"consumer-iphonesimulator", dev)
    verify(tmp, "consumer search paths")
    absent.replace(dev)
    verify(tmp)

    validate = ARCHIVER["verify_archive"]
    validate(archive, out)
    for file, invalid in ((binary,0o600), (notice,0o700)):
        original = file.stat().st_mode & 0o777
        file.chmod(invalid)
        expect_rejection("Unexpected framework permission", lambda:ARCHIVER["mode_for"](file))
        file.chmod(original)

    def bad_archive(fault, reason):
        modified = BytesIO()
        with ZipFile(archive) as src, ZipFile(modified, "w") as dst:
            for entry in src.infolist():
                data = src.read(entry)
                if entry.filename == str(binary.relative_to(root)):
                    if fault=="missing":
                        continue
                    if fault=="mode":
                        entry.external_attr ^= 0o100 << 16
                    if fault=="content":
                        data = data[:-1] + bytes([data[-1] ^ 1])
                dst.writestr(entry, data, compress_type=0)
        expect_rejection("Unexpected archive "+reason, lambda:validate(modified, out, tmp))
        if (tmp/"Distribution").exists():
            raise AssertionError("Files extracted before verification")

    bad_archive("missing","inventory")
    bad_archive("mode","permission")
    bad_archive("content","bytes")
    validate(archive, out, tmp)
    if (tmp/binary.relative_to(root)).stat().st_mode & 0o777 != 0o700:
        raise AssertionError("Extracted binary permission")
    print("Verified intact archive and extraction")


if __name__ == "__main__":
    os.umask(0o077)
    if len(sys.argv)!=3:
        raise SystemExit("Expected private build root and corresponding ZIP")
    work, archive = (Path(arg).resolve() for arg in sys.argv[1:])
    verify(work)
    with TemporaryDirectory(prefix="package-controls.", dir=work) as scratch:
        test(work, archive, Path(scratch))
