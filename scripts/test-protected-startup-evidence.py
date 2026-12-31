"""Exercise startup readers against copies of completed synthetic trials. No devices or services."""
from contextlib import redirect_stdout
from io import StringIO
import json
from pathlib import Path
import re
import runpy
import shutil
import sys
from tempfile import TemporaryDirectory

HERE = Path(__file__).resolve().parent
boot = runpy.run_path(str(HERE/"test-protected-startup.py"))
offer = runpy.run_path(str(HERE/"test-protected-offer.py"))


def altered(text, old, new):
    if old not in text or old == new:
        raise AssertionError("Missing control input")
    return text.replace(old, new, 1)


def reject(read, reason, file, replacement, refresh=None):
    """Change one private copy and require the intended check to reject it."""
    original = file.read_text()
    if replacement == original:
        raise AssertionError("Unchanged control for "+reason)
    if replacement is None:
        file.unlink()
    else:
        file.write_text(replacement)
    try:
        if refresh:
            refresh()
        output = StringIO()
        with redirect_stdout(output):
            read()
    except SystemExit as error:
        if not str(error).startswith(reason):
            raise AssertionError(f"Expected {reason}, got {error}") from error
        return output.getvalue()
    else:
        raise AssertionError("Incorrectly accepted "+reason)
    finally:
        file.write_text(original)
        if refresh:
            refresh()


def check_boot(source):
    boot["verify"](source)
    with TemporaryDirectory(dir=source.parent, prefix="startup-check.") as scratch:
        root = Path(scratch)
        for name in boot["OUTPUTS"]:
            shutil.copyfile(source/name, root/name)
        # The manifest contains absolute paths and the boot log names its simulator.
        log = root/"boot.log"
        log.write_text(altered(log.read_text(), "SecureCom-"+source.name, "SecureCom-"+root.name))

        def refresh():
            (root/"results.sha256").write_text(boot["manifest"](root/n for n in boot["OUTPUTS"]))

        def read():
            boot["verify"](root)

        refresh()
        read()
        failure = "Incomplete protected audio evidence for "
        reject(read, failure+"startup results", root/"warm.log", "")
        reject(read, failure+"startup files", root/"cold.log", None)
        reject(read, failure+"startup inputs", root/"inputs.sha256", "", refresh)
        for old in ("Booting device...", "SecureCom-"+root.name):
            reject(read, failure+"fresh boot", log, altered(log.read_text(), old, "missing"), refresh)
        # A migration can log "Finished plugin ..." before boot completes.
        # Corrupt the final status line and leave migration messages intact.
        missing = re.sub(r"(?m)^([ \t]*)Finished(?=\s*\Z)", r"\1missing", log.read_text())
        reject(read, failure+"fresh boot", log, missing, refresh)
        runs = root/"runs.json"
        for key, value, reason in (("arm", "warm", "startup order"), ("exit", 1, "startup trials cold"),
                                   ("endNs", 0, "startup timing")):
            rows = json.loads(runs.read_text())
            rows[0][key] = value
            output = reject(read, failure+reason, runs, json.dumps(rows), refresh)
            if key == "exit" and "warm passed" not in output:
                raise AssertionError("Failed first call prevented warm control")
        rows = json.loads(runs.read_text())
        rows[1]["startNs"] = rows[0]["endNs"]-1
        reject(read, failure+"startup timing", runs, json.dumps(rows), refresh)

        for arm in ("cold", "warm"):
            path = root/(arm+".log")
            text = path.read_text()
            for pattern, value, reason in (
                (r"^trials 1 2 2$", "trials 1 2 1", arm+" completion"),
                (r"^duplex recover 2 2 ", "duplex recover 1 2 ", "caller roles"),
                (r"^source 1 50 ", "source 1 49 ", "marker identity"),
                (r"^markers 1 50 ", "markers 1 49 ", "marker identity"),
                (r"^markerLatencyUs 2 1 ", "markerLatencyUs 1 1 ", "marker generations"),
                (r"^markerLatencyUs 1 1 \d+ \d+$", "markerLatencyUs 1 1 0 250001", "marker delay"),
            ):
                changed = re.sub(pattern, value, text, count=1, flags=re.MULTILINE)
                reject(read, failure+reason, path, changed, refresh)
        read()
    boot["verify"](source)
    print("Verified cold and warm startup and rejected changed timing, counts, roles, inputs and boot records.")


def check_checkpoint(read, log, caller, stage):
    text = log.read_text()
    peer = "2" if caller == "1" else "1"
    invalid = "Unexpected publisher order result"
    if stage is None:
        reject(read, invalid, log, f"startup checkpoint {peer} senderSource\n"+text)
        return
    expected = f"startup checkpoint {peer} {stage}\n"
    other = "senderSource" if stage == "initialTransport" else "initialTransport"
    for replacement in ("", expected*2, f"startup checkpoint {caller} {stage}\n",
                        f"startup checkpoint {peer} {other}\n", f"startup checkpoint {peer} other\n"):
        reject(read, invalid, log, altered(text, expected, replacement))
    reject(read, invalid, log, expected+altered(text, expected, ""))


def check_offer(source, caller, first, action):
    peer = "2" if caller == "1" else "1"
    original = source/f"{caller}{first}-{action}.log"

    def read(path):
        offer["verify"](path, caller, first, action)

    read(original)
    with TemporaryDirectory() as scratch:
        log = Path(scratch)/original.name
        for suffix in (".log", ".exit", ".control", ".schedule", ".identifier", ".retirement"):
            path = original.with_suffix(suffix)
            if path.is_file():
                shutil.copyfile(path, log.with_suffix(suffix))

        def replay():
            read(log)

        replay()
        text = log.read_text()
        invalid = "Unexpected publisher order result"
        control = "Missing publisher scheduling control"
        reject(replay, control, log.with_suffix(".control"), None)
        reject(replay, control, log.with_suffix(".control"), caller+" "+action)
        reject(replay, control, log.with_suffix(".schedule"), "wrong")
        reject(replay, invalid, log.with_suffix(".exit"), "1\n" if action == "delayed" else "0\n")
        reject(replay, invalid, log, text.splitlines()[0]+"\n")
        reject(replay, invalid, log, altered(text, f"phase {caller} grant matching",
                                            f"phase {peer} grant matching"))
        check_checkpoint(replay, log, caller, None if action == "delayed" else "senderSource")
        if action == "delayed":
            reject(replay, invalid, log, "Error: refusal\n"+text)
            reject(replay, invalid, log, altered(text, "trials 1 "+caller, "trials 1 "+peer))
            # Preserve both local sequences while moving one decision ahead
            # of only the other phone's checkpoint in the shared trace.
            for phase, command in (("accepted", "grant matching"), ("refreshing", "activate activating"),
                                   ("confirmed", "release released")):
                rows = text.splitlines(keepends=True)
                a, b = [i for i, row in enumerate(rows) if row.endswith(" "+phase+"\n")]
                early = f"phase {rows[a].split()[1]} {command}\n"
                rows.remove(early)
                rows.insert(b, early)
                reject(replay, invalid, log, "".join(rows))
            for slot in (caller, peer):
                for item in ("wire confirmed", "release released"):
                    line = f"phase {slot} {item}\n"
                    missing = altered(text, line, "")
                    reject(replay, invalid, log, missing)
                    reject(replay, invalid, log, line+missing)
            reject(replay, invalid, log, altered(text, "finish closed", "finish stopped"))
            reject(replay, invalid, log, altered(text, "wire closed", "wire stopped"))
        else:
            if action == "pending":
                reject(replay, "Missing pending sender control", log.with_suffix(".identifier"), None)
            else:
                reject(replay, invalid, log.with_suffix(".retirement"), None)
            reject(replay, invalid, log, "retirement cause 3\n"+text)
            reject(replay, invalid, log, f"phase {peer} wire probes\n"+text)
            for old, new in (("wire refused-", "wire refused-wrong-"),
                             ("retirement cause ", "retirement cause 8"),
                             (f"phase {peer} wire refused-", f"phase {caller} wire refused-"),
                             (" wire refused-", " poll refused-"), ("Error: refusal", "Error: endpoint EOF")):
                reject(replay, invalid, log, altered(text, old, new))
        replay()
    read(original)
    print("Verified publisher case and rejected changed outcomes", caller, first, action)


def check_scheduled(source, caller, first, action):
    transport = action in offer["TRANSPORTS"]
    verify = offer["verify_transport" if transport else "verify_publication"]
    original = source/f"{caller}{first}-{action}.log"
    verify(original, caller, first, action)
    with TemporaryDirectory() as scratch:
        log = Path(scratch)/original.name
        for suffix in (".log", ".schedule", ".control", ".identifier", ".exit"):
            path = original.with_suffix(suffix)
            if path.is_file():
                shutil.copyfile(path, log.with_suffix(suffix))

        def read():
            verify(log, caller, first, action)

        read()
        missing = "Unexpected initial transport evidence" if transport else "Missing publication evidence"
        result = "Unexpected initial transport result" if transport else "Publication did not complete as scheduled"
        reject(read, missing, log.with_suffix(".control"), None)
        reject(read, result, log.with_suffix(".control"), "wrong")
        reject(read, result, log.with_suffix(".schedule"), "wrong")
        reject(read, result, log.with_suffix(".exit"), "2\n")
        invalid = "Unexpected publisher order result"
        text = log.read_text()
        reject(read, invalid, log, text.splitlines()[0]+"\n")
        refused = action.endswith(("-failed", "-pending"))
        check_checkpoint(read, log, caller, "initialTransport" if refused else None)
        if refused:
            reject(read, invalid, log, altered(text, "retirement cause 1", "retirement cause 4"))
            reject(read, invalid, log, altered(text, "wire refused-", "wire probes\nwire refused-"))
        else:
            reject(read, invalid, log, altered(text, "release released", "release closed"))
        if transport and not action.endswith("-failed"):
            reject(read, missing, log.with_suffix(".identifier"), None)
            for wrong in ("1", "6000000"):
                reject(read, "Unexpected initial transport duration", log.with_suffix(".identifier"), wrong)
        if not transport:
            slot, edge, ms = action.split("-")
            reject(read, result, log.with_suffix(".control"), f"{slot} {edge} {int(ms)*1000-1}")
        read()
    print("Verified scheduled case and rejected changed outcomes", caller, first, action)


if __name__ == "__main__":
    if len(sys.argv) not in (3, 5):
        raise SystemExit("Expected STARTUP_DIRECTORY OFFER_DIRECTORY [PUBLICATION_DIRECTORY TRANSPORT_DIRECTORY]")
    startup, publisher, *extra = [Path(arg).resolve(strict=True) for arg in sys.argv[1:]]
    if any(folder.parent != startup.parent for folder in [publisher, *extra]):
        raise SystemExit("Use results from the same private build")
    check_boot(startup)
    for initiator in ("1", "2"):
        for approval in ("1", "2"):
            for mode in ("delayed", "pending", "withheld"):
                check_offer(publisher, initiator, approval, mode)
            if extra:
                for slot in ("1", "2"):
                    for edge in ("before", "after"):
                        for ms in (125, 4639):
                            check_scheduled(extra[0], initiator, approval, f"{slot}-{edge}-{ms}")
                for action in offer["TRANSPORTS"]:
                    check_scheduled(extra[1], initiator, approval, action)
