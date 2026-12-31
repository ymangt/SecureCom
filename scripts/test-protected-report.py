"""Negative controls for the five groups of protected-audio matrix evidence."""
from hashlib import sha256
import json
from pathlib import Path
import runpy
import shutil
import sys
from tempfile import TemporaryDirectory

reader = runpy.run_path(str(Path(__file__).with_name("report-protected-matrix.py")))
read = reader["summarize"]


def opposite_gaps():
    # Aggregate sent and received counts are equal, but neither sender matches
    # its peer. The close report must retain both discrepancies.
    totals = {}
    reader["record_close"](totals, "12", "smoke",
                           [[13, 12, 11, 3, 8, 0], [10, 10, 11, 4, 7, 0]])
    if totals["immediateClose"] != dict(duplexTrials=1, sealed=23, sent=22, received=22,
                                        inserted=15, excessSeals=1, excessSends=1, excessReceives=1):
        raise AssertionError("Incorrect close totals")
    if totals["closeDifferences"] != [
            dict(roles="12", mode="smoke", sender=1, excessSeals=1, sendMinusReceive=1),
            dict(roles="12", mode="smoke", sender=2, excessSeals=0, sendMinusReceive=-1)]:
        raise AssertionError("Lost opposing close gaps")
    print("Preserved opposite per-sender differences at immediate close")


def tests(source, group):
    # Keep the same build root. Do not edit the original evidence files.
    with TemporaryDirectory(prefix="negative-", dir=source.parent) as scratch:
        root = Path(scratch)
        for name in ("inputs.sha256", "results.sha256", "11.log", "12.log", "21.log", "22.log"):
            shutil.copyfile(source/name, root/name)
        baseline = read(root, group)
        first, inventory = root/"11.log", root/"results.sha256"
        original, manifest = first.read_text(), inventory.read_text()

        def reject(reason, changed, update=True, path=first, expected=None):
            before = path.read_text()
            if changed == before:
                raise AssertionError("Missing test case for " + reason)
            path.write_text(changed)
            if update:
                # Exercise the consistency check even with fresh file hashes.
                inventory.write_text(manifest.replace(sha256(before.encode()).hexdigest(),
                                                       sha256(changed.encode()).hexdigest()))
            try:
                read(root, group)
            except SystemExit as error:
                if expected and str(error) != "Incomplete protected audio evidence for " + expected:
                    raise AssertionError(f"{reason} reached an unrelated check: {error}") from error
                print("Rejected", group, reason)
            else:
                raise AssertionError("Incorrectly accepted " + reason)
            finally:
                path.write_text(before)
                inventory.write_text(manifest)

        def record(prefix):
            return next(line for line in original.splitlines() if line.startswith(prefix))

        def change(reason, prefix, replacement, expected=None):
            line = record(prefix)
            changed = replacement(line)
            reject(reason, original.replace(line+"\n", changed+"\n" if changed else "", 1), expected=expected)

        inputs = root/"inputs.sha256"
        previous = inputs.read_text()
        line = next(s for s in previous.splitlines(keepends=True) if s.endswith("scripts/peer-approval-fixture.swift\n"))
        reject("missing signer", previous.replace(line, ""), path=inputs)
        reject("duplicate signer", previous+line, path=inputs)

        reject("stale digest", original+"\n", False)
        reject("missing completion", "\n".join(original.splitlines()[:-1]))
        first_mode = "recover" if group=="sdk" else "smoke"
        prefix = "duplex "+first_mode+" "
        change("wrong role", prefix, lambda s:s.replace(" 1 1 ", " 2 1 ", 1))
        change("missing verdict", prefix, lambda s:"")
        # An extra refusal does not consume marker or observer rows. A second
        # observer duplex needs its matching ledger and any generation markers.
        if group in {"direct","package","sdk"}:
            mode = "quick-reconnect" if group=="sdk" else "denied"
            change("repeated verdict", "refusal "+mode+" ", lambda s:s+"\n"+s, mode+" extra verdict")
        else:
            start = record(("audit" if group=="observed" else "external")+" smoke ")
            end = record("duplex smoke ")
            reject("repeated verdict", original.replace(end+"\n",end+"\n"+start+"\n"+end+"\n",1),
                   expected="smoke extra verdict")

        def terminal(line, slot, field, value):
            fixed, data = line.split("[",1)
            rows, length = json.JSONDecoder().raw_decode("["+data)
            rows[slot][field] = value
            return fixed + json.dumps(rows) + ("["+data)[length:]

        change("zero insert", prefix, lambda line:terminal(line,1,4,0))
        change("more sends than seals", prefix, lambda line:terminal(line,0,0,1))
        if group in {"direct","package","sdk"}:
            change("more receives than sends", prefix, lambda line:terminal(line,1,2,99999), "receive surplus")
        if group == "sdk":
            sound = "permittedSound 1 2 render 3 both both both"
            def heard(line):
                return lambda s:line+"\n"+s
            for reason, line in [("sound with a closed permission", sound.replace("both both both", "both closed both")),
                                 ("sound in the other direction", sound.replace("both both both", "both capture both")),
                                 ("sound captured before the permission", sound.replace("render 3 both", "capture 3 render"))]:
                change(reason, prefix, heard(line), "permitted sound")
            first.write_text(original.replace(record(prefix), sound+"\n"+record(prefix), 1))
            inventory.write_text(manifest.replace(sha256(original.encode()).hexdigest(),
                                                   sha256(first.read_bytes()).hexdigest()))
            if "11 1 2 render 3 both both both" not in read(root, group).get("permittedSound", []):
                raise AssertionError("Lost permitted sound")
            first.write_text(original)
            inventory.write_text(manifest)
        if group in {"observed","external"}:
            change("extra terminal receipt", prefix, lambda line:terminal(line,1,2,99999))
            change("extra terminal seal", prefix, lambda line:terminal(line,0,0,99999))
        if group in {"sdk","observed","direct"}:
            # Reproduce source starvation, extra runs and timing failures with
            # exactly one bad field. Keep the other measurements and hashes valid.
            def field(index, value):
                def replace(line):
                    parts = line.split()
                    parts[index] = str(value)
                    return " ".join(parts)
                return replace

            for reason, prefix, index, value in [
                ("short source", "source 1 ", 2, 48),
                ("missing marker", "markers 1 ", 2, 49),
                ("extra markers", "markers 2 ", 2, 54),
                ("out of order", "markers 2 ", 4, 4),
                ("stretched marker sequence", "markers 1 ", 5, 7450),
                ("short marker", "markers 1 ", 6, 1),
            ]:
                change(reason, prefix, field(index, value), "marker identity")
            change("latency", "markerLatencyUs 1 1 ", field(3, 250001), "marker delay")
            change("late final marker", "markerLatencyUs 2 1 ", field(4, 250001), "marker delay")
            change("negative final delay", "markerLatencyUs 2 2 ", field(4, -1), "marker delay")
            change("generation", "markerLatencyUs 2 1 ", field(1, 1), "marker generations")
            change("callback gap", "callbackGapUs ", field(3, -1), "callback samples")
        if group == "sdk":
            change("missing preflight timer", "stopped shorter-preflight", lambda s:"")
            change("missing refusal", "refusal quick-reconnect ", lambda s:"")
            change("wrong SDK actor", "sdk-event paused-new-track ", lambda s:s[:-1]+"2")
            change("missing refresh", "sdk-refresh token-refresh ", lambda s:"")
            change("missing refreshed lease limit", "stopped token-refresh-expiry", lambda s:"")
            change("missing room move", "sdk-event paused-room-moved ", lambda s:"")
            change("missing early retirement", "sdk-event token-before-watch ", lambda s:"")
            change("unrelated early refusal", "refusal token-before-watch ",
                   lambda s:s.replace("refused-room", "refused-track"))
            change("refused refresh", "sdk-refresh paused-token-refresh-repeated ",
                   lambda s:s.replace("sdk-refresh", "sdk-event"))
            change("survived changed kind", "sdk-event token-kind-change ",
                   lambda s:s.replace("sdk-event", "sdk-refresh"))
        if group == "direct":
            change("missing stop after interruption", "stopped interrupt", lambda s:"")
            change("missing main actor stop", "stopped block-main-progress", lambda s:"")
            change("missing main actor expiry", "refusal block-main-lease 1 ", lambda s:"")
            change("missing owner verdict", "owner disposal ", lambda s:"")
        if group in {"package","direct"}:
            change("wrong order cause", "refusal out-of-order ", lambda s:s.replace("-recovery","-grant"),
                   "out-of-order refusal")
            change("wrong reuse cause", "refusal repeated-token ", lambda s:s.replace("-grant","-recovery"),
                   "repeated-token refusal")
            change("missing refusal", "refusal withhold-accepting ", lambda s:"")
            change("missing peer", "refusal replacement 2 ", lambda s:"")
            change("wrong cause", "refusal denied ", lambda s:s.replace("-grant","-progress"))
            change("wrong terminal", "termination pause-close ", lambda s:"termination pause-close peerAlert")
            change("slow cancellation", "interrupted overlap ", lambda s:"interrupted overlap 1600 ms")
            change("missing success", "duplex delay-ready ", lambda s:"")
        if group in {"observed","external"}:
            def one_probe(line):
                tag, mode, data = line.split(" ",2)
                result = json.loads(data)
                row = result["totals"][0]
                assert row["g"] == 1 and result["totals"][-1]["g"] == 2
                row["inserted"] = row["received"] - 1
                if group == "observed":
                    row["withheld"] = 1
                return f"{tag} {mode} "+json.dumps(result)
            change("one probe in first generation", ("audit" if group=="observed" else "external")+" recover ",
                   one_probe, "probe coverage")
            _, _, raw = original.splitlines()[0].split(" ",2)
            fields = ["encoded", "received", "inserted", "slot", "g"]
            if group == "observed":
                fields += ["queueDrops", "unreceived", "irregular", "unwritten", "serverWrites", "sealAttempts",
                           "captureCallbacks", "renderCallbacks"]
                reject("inconsistent tail", original.replace('"tailOnly":true','"tailOnly":false',1))
                for reason, field, value in [("missing handoff times", "timing", {}), ("allowed tail", "delivery", "explained")]:
                    result = json.loads(raw)
                    result["totals"][0][field] = value
                    reject(reason, original.replace(raw, json.dumps(result),1), expected="handoff times")
                for reason, key, value in [
                    ("missing handoff marked delivered", "missing", dict(before=1, overlap=0, after=0)),
                    ("negative handoff count", "all", dict(before=json.loads(raw)["totals"][0]["sent"]+1,
                                                             overlap=-1, after=0)),
                    ("invalid overlap", "localOverlap", True), ("extra overlap", "localOverlap", 10**9),
                    ("unknown handoff category", "missing", dict(before=0, overlap=0, unknown=0)),
                ]:
                    result = json.loads(raw)
                    result["totals"][0]["timing"][key] = value
                    reject(reason, original.replace(raw, json.dumps(result),1), expected="handoff times")
            else:
                fields += ["unobservedAtClose", "ingress", "checkpoint"]
            for field in fields:
                result = json.loads(raw)
                if field in ("captureCallbacks", "renderCallbacks"):
                    result["totals"][0][field] = 0
                else:
                    result["totals"][0][field] += 1
                reject(field, original.replace(raw, json.dumps(result),1))
            result = json.loads(raw)
            result["blanks"]["failed"] = -1
            reject("invalid silence count", original.replace(raw, json.dumps(result),1))
        if read(root,group) != baseline:
            raise AssertionError("Baseline changed")
        print("Matched",group,baseline["trials"],"unmodified trials")


if __name__ == "__main__":
    if not sys.argv[1:]:
        raise SystemExit("Expected complete evidence directories from the matrix runner")
    opposite_gaps()
    for arg in sys.argv[1:]:
        folder = Path(arg).resolve()
        group = folder.name.split(".")[0]
        if group not in {"observed","external","sdk","package","direct"}:
            raise SystemExit("Unknown protected audio group")
        tests(folder, group)
