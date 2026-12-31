"""Compare two trusted, locally built arm64 frameworks, without rewriting them."""
from hashlib import sha256
from pathlib import Path
import struct

ROOT = Path("build/Phase1B/mandatory")
BINARY = "LiveKitWebRTC.framework/LiveKitWebRTC"


def check(ok, message):
    if not ok:
        raise ValueError(message)


def sections(image):
    # mach_header_64, segment_command_64 and section_64 from <mach-o/loader.h>.
    magic, cpu, _, _, commands, size, _, _ = struct.unpack_from("<8I", image)
    check(magic == 0xfeedfacf and cpu == 0x0100000c, "expected thin arm64")
    cursor, end = 32, 32 + size
    result = {}
    for _ in range(commands):
        command, length = struct.unpack_from("<II", image, cursor)
        check(length >= 8 and cursor + length <= end <= len(image), "invalid load command")
        if command == 0x19:  # LC_SEGMENT_64
            count, = struct.unpack_from("<I", image, cursor + 64)
            check(length == 72 + 80 * count, "invalid segment size")
            for index in range(count):
                entry = cursor + 72 + 80 * index
                name, segment, address, n, offset = struct.unpack_from("<16s16sQQI", image, entry)
                if not offset:
                    continue  # No bytes on disk, e.g. zero-fill.
                key = (segment, name)
                check(key not in result and offset+n <= len(image), "invalid section")
                result[key] = (address, n, offset, sha256(image[offset:offset+n]).digest())
        cursor += length
    check(cursor == end and (b"__TEXT".ljust(16,b"\0"), b"__text".ljust(16,b"\0")) in result,
          "missing code section")
    return result


def read(directory):
    expected = [sha256(Path(__file__).with_name(name).read_bytes()).hexdigest()
                for name in ("boundaries.py", "QueueScope.hpp")]
    check((directory / "overlay.sha256").read_text().splitlines() == expected, "stale overlay")
    inventory = {}
    for path in sorted((directory / "LiveKitWebRTC.framework").rglob("*")):
        if path.is_file():
            inventory[str(path.relative_to(directory))] = sha256(path.read_bytes()).hexdigest()
    lines = [digest + "  " + path for path, digest in inventory.items()]
    check(lines == (directory / "framework.sha256").read_text().splitlines(), "framework changed")
    digest = inventory.pop(BINARY)
    return inventory, digest, sections((directory / BINARY).read_bytes())


if __name__ == "__main__":
    for sdk in ("iphonesimulator", "iphoneos"):
        before, first, a = read(ROOT / "instrumented" / sdk)
        after, second, b = read(ROOT / "rebuilt" / sdk)
        check(before == after, "different framework resources or headers")
        check(a == b, "different file-backed sections")
        check(first == second, "different complete framework binaries, including linker metadata")
        print(sdk, "matching file-backed sections", len(a), "identical whole-image SHA-256", first)
