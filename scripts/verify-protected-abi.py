"""Enforce the pinned split between the app compiler and Chromium's C++ ABI."""
from pathlib import Path
from subprocess import check_output
import sys


def symbols(obj):
    return check_output(["xcrun", "nm", str(obj)], text=True)


def verify(media, sender):
    bridge = symbols(media)
    if any(name in bridge for name in ("webrtc", "FrameEncryptor", "FrameDecryptor", "__Cr")):
        raise SystemExit("WebRTC C++ interface in the application bridge")
    install = "scInstallProtection:perform:prepare:transform:ticket:"
    attach = "scBindReceiver:ticket:trailer:"
    if not all(s in bridge for s in ("SCProtectedGate", install, attach, "prepareEy", "transformEybj")):
        raise SystemExit("Missing scalar media bridge")
    native = symbols(sender)
    if not all(s in native for s in (install, attach, "ProtectedEncoder7Encrypt", "ProtectedDecoder7Decrypt")):
        raise SystemExit("Missing native WebRTC codec interface")
    for method in ("ProtectedEncoder7Encrypt", "ProtectedDecoder7Decrypt"):
        matches = [s for s in native.splitlines() if method in s]
        if len(matches) != 1 or "__Cr" not in matches[0] or "webrtc" not in matches[0]:
            raise SystemExit("Unexpected WebRTC codec ABI")
    print("Verified WebRTC codec ownership and scalar media bridge")


if __name__ == "__main__":
    if len(sys.argv) != 3:
        raise SystemExit("Expected Media.o and RTCRtpSender.o")
    verify(*map(Path, sys.argv[1:]))
