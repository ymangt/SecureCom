"""Exercise embedded package checks independently from signature verification."""
from contextlib import contextmanager
from pathlib import Path
import runpy
import shutil
import sys
from tempfile import TemporaryDirectory

CHECK = runpy.run_path(str(Path(__file__).with_name("protected-app.py")))


def trial(source, platform, root):
    app = root / "Application.app"
    shutil.copytree(source, app, symlinks=True)
    frameworks = app / "Frameworks"
    media = frameworks / "SecureMedia.framework"
    binary = media / "SecureMedia"
    rtc = frameworks / "LiveKitWebRTC.framework/LiveKitWebRTC"

    def verify():
        CHECK["embedded"](app, platform)

    @contextmanager
    def reject(reason):
        yield
        try:
            verify()
        except SystemExit as error:
            if str(error) not in ("Protected app check failed for " + reason,
                                  "Protected package verification failed for " + reason):
                raise
            print("Rejected", reason)
        else:
            raise AssertionError(reason)

    def mutate(path, reason, old, new):
        original = path.read_bytes()
        assert old in original
        with reject(reason):
            path.write_bytes(original.replace(old, new))
        path.write_bytes(original)

    verify()
    with reject("framework set"):
        media.rename(root / "held")
    (root / "held").rename(media)
    duplicate = frameworks / "LiveKit.framework"
    with reject("framework set"):
        duplicate.mkdir()
        (duplicate / "LiveKit").write_bytes(b"duplicate")
    shutil.rmtree(duplicate)
    with reject("framework set"):
        (app / "Resources" / "LiveKit.framework").mkdir(parents=True)
    (app / "Resources" / "LiveKit.framework").rmdir()
    with reject("unexpected executable"):
        (app / "Renamed").write_bytes(b"\xcf\xfa\xed\xfe" + b"unexpected")
    (app / "Renamed").unlink()
    with reject("runtime images"):
        rtc.rename(root / "rtc")
    (root / "rtc").rename(rtc)
    for path in (binary, rtc):
        marker = CHECK["CHECK"]["INSTALL"]
        mutate(path, "protected registration", marker, b"x" * len(marker))
    mutate(binary, "protected profile", b"securecom-call/3", b"securecom-call/4")
    mutate(binary, "fixture or key logging", b"securecom-call/3", b"SC_INSTALL_TEST")
    mutate(binary, "SDK logging", b"DisabledLogger", b"Enabled_Logger")
    image = app / "SecureCom.debug.dylib" if (app / "SecureCom.debug.dylib").exists() else app / "SecureCom"
    mutate(image, "approval-only controls", b"Audio unavailable", b"Audio is enabled!")
    for marker in (b"Join Audio", b"prepare-microphone", b"setMicrophoneEnabled", b"AVAudioEngine"):
        mutate(image, "approval-only controls", b"Peer acceptance verified", marker.ljust(24))
    for marker in (b"SC_INITIAL_AUDIO", b"SC_AUDIO_CASE", b"SC_ALLOW_LOCAL_MICROPHONE", b"SimulatorMicrophoneTests"):
        mutate(image, "fixture or key logging", b"Peer acceptance verified", marker)
    mutate(image, "protected microphone owner", b"microphoneE0", b"microphoneX0")
    mutate(image, "fixture or key logging", b"Microphone off", b"SSLKEYLOGFILE!")
    mutate(binary, "camera discovery isolation", b"securecom-call/3", b"AVCaptureDeviceDiscoverySession")
    mutate(binary, "SecureMedia binary", b"SecureCom SFrame media v3\0", b"SecureCom SFrame media v3X")
    privacy = media / "PrivacyInfo.xcprivacy"
    original = privacy.read_bytes()
    with reject("SecureMedia PrivacyInfo.xcprivacy"):
        privacy.write_bytes(original + b" ")
    privacy.write_bytes(original)
    with reject("notice"):
        (app / "OpenSSL.txt").rename(root / "notice")
    (root / "notice").rename(app / "OpenSSL.txt")
    verify()
    print("Original embedded package and restored copy matched")


if __name__ == "__main__":
    if len(sys.argv) != 3 or sys.argv[2] not in ("iphoneos", "iphonesimulator"):
        raise SystemExit("Expected an app bundle and iphoneos or iphonesimulator")
    CHECK["distribution"](CHECK["DIST"])
    with TemporaryDirectory(prefix="sc-embedded-") as tmp:
        sources = Path(tmp) / "source"
        shutil.copytree(CHECK["ROOT"] / "SecureCom", sources)
        CHECK["application_boundary"](sources)
        for command in ("model.joinAudio(id)", "model.requestMicrophoneAccess(id)",
                        "AVAudioApplication.requestRecordPermission()", "ProtectedAudioCall.microphoneCall()"):
            (sources / "NewView.swift").write_text(command)
            try:
                CHECK["application_boundary"](sources)
            except SystemExit as error:
                if str(error) != "Protected app check failed for initial audio entry points":
                    raise
                print("Rejected extra audio entry point")
            else:
                raise AssertionError(command)
        trial(Path(sys.argv[1]), sys.argv[2], Path(tmp))
