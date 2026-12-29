"""Local, opt-in reuse of a matched pair of signed simulator test products.

Only Xcode's two Build/Products snapshots are eligible. The harness always
provisions its own devices and credentials and checks the embedded package.
"""
from hashlib import sha256
import json
import os
from pathlib import Path
import platform
import re
import shutil
import stat
import subprocess
import sys
from tempfile import mkdtemp

ROOT = Path(__file__).resolve().parents[1]
CACHE = ROOT / "build/AudioProducts"
PRODUCTS = Path("ui-developer/Build/Products")
SCHEMES = ("SecureComPaired", "SecureComChecks")


def require(condition, reason):
    if not condition:
        raise SystemExit("Audio product reuse refused: " + reason)


def inventory(base, paths):
    # Include file modes, names and empty directories. Reject links before
    # descending, including links hidden in otherwise valid product bundles.
    result = {}
    def visit(path):
        name = str(path.relative_to(base))
        mode = path.lstat().st_mode
        if stat.S_ISDIR(mode):
            result[name] = "directory"
            for child in sorted(path.iterdir()):
                visit(child)
        else:
            require(stat.S_ISREG(mode), "unexpected file type")
            h = sha256()
            with path.open("rb") as stream:
                for block in iter(lambda: stream.read(1024 * 1024), b""):
                    h.update(block)
            result[name] = [stat.S_IMODE(mode), h.hexdigest()]
    for path in paths:
        visit(base / path)
    return sha256(json.dumps(result, sort_keys=True).encode()).hexdigest()


def tools():
    def read(*args):
        return subprocess.check_output(args, text=True).strip()
    return dict(arch=platform.machine(), system=platform.mac_ver()[0], path=str(ROOT),
                developer=read("xcode-select", "-p"), xcode=read("xcodebuild", "-version"),
                compiler=read("xcrun", "swiftc", "--version"),
                sdk=read("xcrun", "--sdk", "iphonesimulator", "--show-sdk-path"),
                sdkBuild=read("xcrun", "--sdk", "iphonesimulator", "--show-sdk-build-version"),
                configuration="Debug/developer", runtime="iOS-27-2", schemes=SCHEMES,
                environment={k:os.environ.get(k) for k in (
                    "DEVELOPER_DIR", "TOOLCHAINS", "SDKROOT", "ARCHS", "SC_BUILD_JOBS",
                    "SWIFT_VERSION", "OTHER_SWIFT_FLAGS", "SWIFT_ACTIVE_COMPILATION_CONDITIONS",
                    "ONLY_ACTIVE_ARCH", "IPHONEOS_DEPLOYMENT_TARGET", "ENABLE_TESTABILITY")})


def key(root, toolchain):
    inputs = [
        "SecureCom", "SecureComTests", "SecureComSmokeTests", "SecureCom-Info.plist",
        "SecureCom-Simulator-Info.plist", "SecureCom.xcodeproj/project.xcproj",
        "SecureCom.xcodeproj/xcshareddata", "SecureMedia", "Vendor/ProtectedMedia.json",
        "Vendor/ProtectedApp/Package.swift", "Vendor/ProtectedApp/archive.sha256",
        "scripts/test-initial-audio.sh", "scripts/audio_build_cache.py",
        "scripts/protected-app.py", "scripts/verify-protected-release.py",
    ]
    inputs.extend(json.loads((root / "Vendor/ProtectedMedia.json").read_text())["recipes"])
    # Distribution is independently byte-checked against ProtectedMedia.json
    # before both a fresh build and reuse. Never copy its source archive here.
    return sha256(json.dumps([toolchain, inventory(root, inputs)], sort_keys=True).encode()).hexdigest()


def private_dir(path):
    require(path.resolve() == path and path.is_dir() and path.owner() == Path.home().owner()
            and not path.stat().st_mode & 0o077, "private local directory required")


def product_hash(path, index):
    require(path.is_dir() and not path.is_symlink(), "missing product directory")
    runs = list(path.glob("*.xctestrun"))
    expected = SCHEMES[:index + 1]
    require(len(runs) == len(expected) and
            all(run.is_file() and not run.is_symlink() for run in runs) and
            all(sum(run.name.startswith(name + "_") for run in runs) == 1 for name in expected),
            "test plan selection")
    require((path / "Debug-iphonesimulator/SecureCom.app/SecureCom").is_file(), "missing launcher")
    return inventory(path, ["."])


def copy_verified(source, target, index, digest):
    require(product_hash(source, index) == digest, "changed stored build")
    require(not target.exists() and not target.is_symlink(), "existing destination")
    target.parent.mkdir(parents=True, exist_ok=True)
    shutil.copytree(source, target, symlinks=True)
    require(product_hash(target, index) == digest, "copy changed")


def prepare(work):
    require(not os.environ.get("CI") and not os.environ.get("XCODE_XCCONFIG_FILE")
            and not os.environ.get("SC_TEST_FLAGS"), "only local default test settings")
    CACHE.mkdir(mode=0o700, exist_ok=True)
    private_dir(CACHE)
    ident = key(ROOT, tools())
    (work / "inputs.sha256").write_text(ident)
    entry = CACHE / ident
    if not entry.exists() and not entry.is_symlink():
        print("Building fresh test products")
        return
    private_dir(entry)
    meta = entry / "products.json"
    require(meta.is_file() and not meta.is_symlink(), "missing inventory")
    stored = json.loads(meta.read_text())
    require(stored["key"] == ident and len(stored["hashes"]) == 2, "input mismatch")
    for i, target in enumerate((work / PRODUCTS, work / "hosted-products")):
        copy_verified(entry / SCHEMES[i], target, i, stored["hashes"][i])
    (work / "reused.json").write_text(json.dumps(stored))
    print("Reused both verified test products")


def publish(work):
    ident = (work / "inputs.sha256").read_text()
    require(key(ROOT, tools()) == ident, "inputs changed while building")
    private_dir(CACHE)
    stage = Path(mkdtemp(dir=CACHE))
    try:
        hashes = []
        for i, source in enumerate((work / "paired-products", work / PRODUCTS)):
            digest = product_hash(source, i)
            copy_verified(source, stage / SCHEMES[i], i, digest)
            hashes.append(digest)
        (stage / "products.json").write_text(json.dumps(dict(key=ident, hashes=hashes)))
        require(not (CACHE / ident).exists(), "concurrent publication")
        stage.rename(CACHE / ident)
        print("Saved matching simulator products for local iteration")
    finally:
        if stage.exists():
            shutil.rmtree(stage)


def main(command, work):
    require(work.parent == ROOT / "build" and re.fullmatch(r"AudioSetup\.[a-zA-Z0-9]{8}", work.name),
            "disposable audio harness only")
    private_dir(work)
    if command == "prepare":
        prepare(work)
    elif command == "save-ui":
        copy_verified(work / PRODUCTS, work / "paired-products", 0, product_hash(work / PRODUCTS, 0))
    elif command == "activate":
        stored = json.loads((work / "reused.json").read_text())
        require(stored["key"] == key(ROOT, tools()), "inputs changed after setup")
        host = work / "hosted-products"
        require(product_hash(host, 1) == stored["hashes"][1], "changed test host")
        (work / PRODUCTS).rename(work / "paired-products")
        host.rename(work / PRODUCTS)
    elif command == "publish":
        publish(work)
    else:
        raise SystemExit("Unknown audio product action")


if __name__ == "__main__":
    os.umask(0o077)
    main(sys.argv[1], Path(sys.argv[2]))
