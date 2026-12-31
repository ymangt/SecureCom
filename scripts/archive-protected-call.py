"""Archive the unsigned integration files only after both builds verify."""
from hashlib import sha256
import io
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo

ROOT = Path(__file__).resolve().parents[1]


def mode_for(path):
    binary = path.parent.name == path.name + ".framework"
    if bool(path.stat().st_mode & stat.S_IXUSR) != binary:
        raise SystemExit("Unexpected framework permission")
    return stat.S_IFREG | (0o755 if binary else 0o644)


def verify_archive(source, distribution, dest=None):
    expected = {str(p.relative_to(distribution.parent)):p
                for p in distribution.rglob("*") if p.is_file()}
    with ZipFile(source) as archive:
        if sorted(expected) != sorted(archive.namelist()):
            raise SystemExit("Unexpected archive inventory")
        for name, path in expected.items():
            item = archive.getinfo(name)
            if item.create_system != 3 or item.external_attr >> 16 != mode_for(path):
                raise SystemExit("Unexpected archive permission")
            if item.file_size != path.stat().st_size or archive.read(item) != path.read_bytes():
                raise SystemExit("Unexpected archive bytes")
        if dest is None:
            return
        # Extract into a fresh private directory only after validating every
        # entry. Use paths from the local distribution, never arbitrary ZIP paths.
        (dest/"Distribution").mkdir(mode=0o700)
        for name in expected:
            item = archive.getinfo(name)
            target = Path(archive.extract(item, dest))
            target.chmod(item.external_attr >> 16 & 0o700)


def build(work, pin):
    folder = work / "shipment"
    distribution = folder / "Distribution"
    data = io.BytesIO()
    entries = []
    with ZipFile(data, "w") as output:
        for path in sorted(distribution.rglob("*"), key=str):
            if path.is_symlink():
                raise SystemExit("Unexpected symlink")
            if path.is_dir():
                continue
            name = path.relative_to(distribution).as_posix()
            payload = path.read_bytes()
            entries.append(f"{sha256(payload).hexdigest()}  ./{name}\n")
            item = ZipInfo("Distribution/"+name)
            item.create_system = 3
            item.external_attr = mode_for(path) << 16
            output.writestr(item, payload, compress_type=ZIP_DEFLATED, compresslevel=6)
    manifest = "".join(entries).encode()
    if sha256(manifest).hexdigest() != pin:
        raise SystemExit("Unexpected distribution inventory")
    verify_archive(data, distribution)
    return data.getvalue(), manifest


def main(first, second, dest):
    os.umask(0o077)
    subprocess.run([sys.executable, "-B", ROOT/"scripts/verify-protected-release.py", first, second], check=True)
    pin = json.loads((ROOT/"Vendor/ProtectedMedia.json").read_text())["distributionSHA256"]
    payload, manifest = build(first, pin)
    if (payload,manifest) != build(second, pin):
        raise SystemExit("Archive bytes or executable permissions differ")
    dest.mkdir(mode=0o700)
    name = f"SecureMedia-v0.5-{pin[:12]}.zip"
    digest = sha256(payload).hexdigest()
    (dest/name).write_bytes(payload)
    (dest/"contents.sha256").write_bytes(manifest)
    (dest/"archive.sha256").write_text(f"{digest}  {name}\n")
    print(f"Verified both archives and wrote {dest/name}")


if __name__ == "__main__":
    if len(sys.argv) != 4:
        raise SystemExit("Expected two private build roots and a new output directory")
    main(*(Path(p).resolve() for p in sys.argv[1:]))
