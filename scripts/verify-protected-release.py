"""Check the unsigned, private SFrame integration package against reviewed pins."""
from hashlib import sha256
import json
from pathlib import Path
import plistlib
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
PINS = json.loads((ROOT / "Vendor/ProtectedMedia.json").read_text())
VENDOR = json.loads((ROOT / "Vendor/dependencies.json").read_text())
INSTALL = b"scInstallProtection:perform:prepare:transform:ticket:"
ATTACH = b"scBindReceiver:ticket:trailer:"
FORBIDDEN = (b"scSetAudioFixture:", b"SCNativeGate", b"takeReceipts", b"ObservedGate",
             b"sc_fixture_observe", b"SC_LOOPBACK_RECEIPTS", b"SC_PEER_TEST",
             b"EXPERIMENTAL-SecureCom-v3-M1-", b"SC_M1_FIXTURE", b"ApprovalFixture",
             b"SC_INSTALL_TEST", b"fixtureRejectObsoleteTrack", b"fixtureSDKEvent", b"fixtureStatus",
             b"fixtureBeforeWatch", b"fixturePreflight")
NOTICES = {"LiveKit-FFI.txt", "LiveKit-Swift-NOTICE.txt", "LiveKit-Swift.txt",
           "OpenSSL.txt", "SFrame.txt", "WebRTC-PATENTS.txt", "WebRTC.md"}


def require(ok, cause):
    if not ok:
        raise SystemExit("Protected package verification failed for " + cause)


def audio_only(data):
    # The audio-only fork must never instantiate the camera discovery singleton.
    require(not any(s in data for s in (b"supportedMultiCamDeviceSets", b"AVCaptureDeviceDiscoverySession",
                                        b"_TtC7LiveKit13DeviceManager")), "camera discovery isolation")


def digest(path):
    return sha256(path.read_bytes()).hexdigest()


def inputs():
    sources = [p for p in (ROOT / "SecureMedia").rglob("*") if p.is_file()]
    sources += [ROOT / name for name in PINS["recipes"]]
    require(all(p.is_file() and not p.is_symlink() for p in sources), "source files")
    lines = sorted(f"{p.relative_to(ROOT)}\0{digest(p)}\n" for p in sources)
    require(sha256("".join(lines).encode()).hexdigest() == PINS["inputSHA256"], "input revision")
    return len(lines)


def verify(work):
    package = work / "shipment"
    out = package / "Distribution"
    require(out.is_dir() and not out.is_symlink(), "distribution")
    names = ("SecureMedia", "LiveKitWebRTC", "RustLiveKitFFI")
    for name in names:
        require((out/(name+".xcframework")).is_dir(), "missing "+name)
    require({p.name for p in out.iterdir()} == {"Notices", *(n+".xcframework" for n in names)}, "top level")
    require({p.name for p in (out / "Notices").iterdir()} == NOTICES, "third-party notices")
    entries = []
    for path in sorted(out.rglob("*"), key=str):
        require(not path.is_symlink(), "unexpected symlink")
        if path.is_dir():
            continue
        require(path.is_file(), "non-file")
        data = path.read_bytes()
        require(data and not any(value in data for value in FORBIDDEN), "fixture isolation")
        if path.name == "SecureMedia":
            audio_only(data)
        if path.name in ("SecureMedia", "LiveKitWebRTC"):
            require(INSTALL in data and ATTACH in data, path.name+" mandatory registration")
            sdk = "iphonesimulator" if "ios-arm64-simulator" in path.parts else "iphoneos"
            require(sha256(data).hexdigest() == PINS["binaries"][path.name][sdk], path.name+" binary")
        require(str(ROOT).encode() not in data and b"/private/var/folders/" not in data, "workspace path")
        # The already pinned upstream Rust binaries contain vendor build paths.
        if path.name != "RustLiveKitFFI":
            require(b"/Users/" not in data, "host path")
        entries.append(f"{sha256(data).hexdigest()}  ./{path.relative_to(out)}\n")
    manifest = "".join(entries).encode()
    require(manifest == (package / "contents.sha256").read_bytes(), "complete inventory")
    require(sha256(manifest).hexdigest() == PINS["distributionSHA256"], "reviewed package")
    for name in names:
        xc = out / (name+".xcframework")
        info = plistlib.loads((xc / "Info.plist").read_bytes())
        slices = info["AvailableLibraries"]
        require(len(slices) == 2 and [s.get("SupportedPlatformVariant") for s in slices] == [None,"simulator"],
                name+" platforms")
        for item in slices:
            sdk = "iphonesimulator" if item.get("SupportedPlatformVariant") else "iphoneos"
            variant = item["LibraryIdentifier"]
            require("arm64" in item["SupportedArchitectures"] and item["SupportedPlatform"] == "ios",
                    name+" architecture")
            fw = xc / variant / (name+".framework")
            require(item["LibraryPath"] == fw.name and item["BinaryPath"] == fw.name+"/"+name, name+" paths")
            binary = fw / name
            privacy = plistlib.loads((fw / "PrivacyInfo.xcprivacy").read_bytes())
            require(not privacy.get("NSPrivacyTracking", False), name+" privacy manifest")
            props = plistlib.loads((fw / "Info.plist").read_bytes())
            require(props["CFBundleExecutable"] == name and props.get("DTPlatformName", sdk) == sdk, name+" metadata")
            platform = "IOS" if sdk == "iphoneos" else "IOSSIMULATOR"
            version = subprocess.check_output(["xcrun","vtool","-arch","arm64","-show-build",binary],text=True)
            require("platform "+platform+"\n" in version, name+" platform")
            if name == "RustLiveKitFFI":
                locked = VENDOR["frameworks"]["livekit-ffi-xcframework"]["binarySHA256"][variant]
                require(digest(binary) == locked, name+" binary")
                continue
            raw = binary.read_bytes()
            if name == "LiveKitWebRTC":
                require(digest(binary) == digest(work / "rtc" / sdk / fw.name / name), name+" build")
                continue
            require(props["MinimumOSVersion"] == "27.0", "deployment")
            for marker in (b"SCProtectedGate", b"X25519MLKEM768", b"securecom-call/3",
                           b"EXPERIMENTAL-SecureCom-v3-SFrame-slot1", b"EXPERIMENTAL-SecureCom-v3-SFrame-slot2",
                           b"SecureCom SFrame media v3", b"SecureCom SFrame tracks v3"):
                require(marker in raw, "missing protected profile")
            api, = (fw / "Modules/SecureMedia.swiftmodule").glob("*.swiftinterface")
            public = api.read_text()
            require("public actor ProtectedAudioCall" in public and "public struct CallConsent" in public
                    and "public struct CallDescriptor" in public and public.count("public func approval(") == 1
                    and "public struct MediaGrant" in public
                    and public.count("public static func microphoneCall()") == 1
                    and public.count("public let duplexProgress:") == 1
                    and public.count("func shortenLease(to ") == 1
                    and public.count("public struct Retirement ") == 1
                    and public.count("public let systemInputRunning:") == 1, "consumer interface")
            require(all(x not in public for x in ("LiveKit", "CProtectedMedia", "SCPeer",
                        "sc_install", "SCProtectedGate", "OpenSSL", "sc_sframe")), "private imports")
            exports = sorted(subprocess.check_output(["nm","-gjU",binary]).splitlines())
            require(len(exports) == PINS["exports"] and all(b"11SecureMedia" in x for x in exports), "export surface")
            require(sha256(b"\n".join(exports)+b"\n").hexdigest() == PINS["exportSHA256"], "ABI")
            linked = subprocess.check_output(["otool","-L",binary],text=True).splitlines()[1:]
            deps = {line.strip().split(" (")[0] for line in linked}
            extra = {d for d in deps if not d.startswith(("/System/Library/", "/usr/lib/"))}
            require(extra == {f"@rpath/{n}.framework/{n}" for n in names} and
                    not any("libcrypto" in d or "libssl" in d for d in deps), "dynamic dependencies")
            linkmap = (package / (sdk+".linkmap")).read_bytes()
            for component in ("SecureMedia.o", "PeerTLS.o", "Media.o", "libsframe.a(",
                              "libcrypto.a(", "libssl.a(", "LiveKit.o", "_sc_install", "_sc_media_create"):
                require(component.encode("ascii") in linkmap, "missing linked component "+component)
            require(not any(x.encode("ascii") in linkmap for x in ("Observed.o", "ApprovalFixture", "_sc_compare",
                        "_sc_distinct", "_sc_fixture_observe", "ProtectedMediaHarness/", "PeerTLSInteropTests/")),
                    "unexpected linked component")
            consumer = package / ("consumer-"+sdk)
            require(consumer.is_file() and not consumer.is_symlink(), "independent linked consumer")
            loads = subprocess.check_output(["otool", "-arch", "arm64", "-L", consumer], text=True).splitlines()[1:]
            custom = {line.strip().split(" (")[0] for line in loads
                      if not line.strip().startswith(("/System/Library/", "/usr/lib/"))}
            require(custom == {"@rpath/SecureMedia.framework/SecureMedia"}, "consumer linkage")
            commands = subprocess.check_output(["otool","-arch","arm64","-l",consumer], text=True).splitlines()
            paths = [commands[i+2].strip().split(" (offset ")[0] for i,line in enumerate(commands)
                     if line.strip() == "cmd LC_RPATH"]
            expected = []
            for dep in names:
                directory = "ios-arm64_x86_64-simulator" if sdk == "iphonesimulator" and dep == "RustLiveKitFFI" else variant
                expected.append(f"path @executable_path/Distribution/{dep}.xcframework/{directory}")
            require(sorted(paths) == sorted(expected), "consumer search paths")
    print(f"Matched {len(entries)} files, six slices, both consumers, seven notices and the protected Swift API")
    return manifest


if __name__ == "__main__":
    if sys.argv[1:2] == ["--audio-only"]:
        require(len(sys.argv)>2, "audio binaries")
        for path in map(Path, sys.argv[2:]):
            data = path.read_bytes()
            require(data, "empty binary")
            audio_only(data)
        print("Verified camera discovery isolation")
        sys.exit(0)
    require(2 <= len(sys.argv) <= 3, "arguments")
    print(f"Matched {inputs()} protected inputs")
    if sys.argv[1] == "--inputs":
        require(len(sys.argv) == 2, "arguments")
    else:
        roots = [Path(arg).resolve() for arg in sys.argv[1:]]
        require(len({(root / "shipment").resolve() for root in roots}) == len(roots), "distinct package roots")
        results = [verify(root) for root in roots]
        require(len(set(results)) == 1, "identical independent builds")
