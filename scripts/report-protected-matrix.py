"""Reconcile complete protected-audio runs from one private build directory."""
from collections import Counter
from hashlib import sha256
import json
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[1]
ROLES = ("11", "12", "21", "22")
# Keep the expected cases independent from the runner's selection logic.
SHARED = set("""smoke recover defer fragment alert truncated altered denied expired stale
no-foreground no-intent no-presence
stale-activate denied-activate expired-activate wrong-activate late-denied-activate
expired-release late-denied-release expired-renew wrong-order stale-release denied-release
wrong-session delayed-release expiry renew stale-renew deny-renew long-renew eof revoke
repeated-token close out-of-order missing-receipt hold-receipt wrong-recovery cancel busy-close
overlap redirect wrong-identity cut mute delete takeover replacement stall duplicate-receipt
pause-close paused-replacement""".split())
BARRIERS = {a+"-"+b for a in ("withhold", "tamper", "delay") for b in
            ("confirming accepting accepted matching tracking binding arming probes ready "
             "activating receipt pausing parking replacing replaced available").split()}
EVENTS = {p+e for p in ("", "paused-") for e in
          ("quick-reconnect full-reconnect republish none-track gcm-track participant new-track "
           "new-owner second-track wrong-source lost-track token-change token-grant-change "
           "token-kind-change token-room-change token-shortened token-invalid-time token-extra-claim "
           "token-identity-change token-join-change token-extra-attribute token-issuer-change "
           "token-source-change token-missing-expiry token-rollback "
           "token-malformed permission-denial wrong-removal room-moved").split()}
REFRESH = {p+e for p in ("", "paused-") for e in ("token-refresh token-refresh-repeated").split()}
BASE = {"smoke", "recover", "fragment", "defer", "renew"}
# These calls pause, recover and then close a second generation.
RECOVERED = {"recover"} | {"delay-"+s for s in ("pausing", "parking", "replacing", "replaced", "available")}
CASES = {"direct": SHARED | BARRIERS | {"markers", "pause", "drop", "interrupt", "block",
                                       "block-main-lease", "block-main-progress"},
         "package": SHARED | BARRIERS,
         "sdk": EVENTS | REFRESH | {"token-before-watch", "token-refresh-expiry", "close",
                                    "recover", "tamper-available", "shorter-preflight"},
         "observed": BASE | {"markers"}, "external": BASE}


def require(ok, reason):
    if not ok:
        raise SystemExit("Incomplete protected audio evidence for " + reason)


def digest(path):
    return sha256(path.read_bytes()).hexdigest()


def inventory(folder, group):
    work = folder.parent
    expected = ["inputs.sha256", *("./"+s+".log" for s in ROLES)]
    manifest = "".join(f"{digest(folder/f)}  {f}\n" for f in expected)
    require(manifest == (folder/"results.sha256").read_text(), group+" role inventory")
    lines = (folder/"inputs.sha256").read_text().splitlines()
    files = Counter()
    for line in lines:
        key, sep, name = line.partition("  ")
        path = (ROOT/name).resolve()
        require(sep and (path.is_relative_to(work) or path.is_relative_to(ROOT))
                and path.is_file() and key == digest(path), group+" inputs")
        files[path] += 1
    # Direct uses the same binary for the endpoint and the other test participant.
    require(files == Counter(p.resolve() for p in inputs_for(work,group)), group+" complete input list")
    return digest(folder/"results.sha256")


def inputs_for(work, group):
    target = {"direct": "protected-client", "sdk": "sdk-probe-client",
              "observed": "observed-client"}.get(group, "shipment/consumer-iphonesimulator")
    server = {"external": work/"receipts/receipt-server",
              "observed": ROOT/"build/Phase1B/mandatory/receipt-server"}.get(
                  group, ROOT/"Backend/private/bin/livekit-server")
    scripts = """node.sh test-protected-matrix.sh test-protected-packets.sh verify-protected-abi.py
                 verify-protected-release.py build-protected-probes.sh build-observed-client.sh
                 build-frame-receipts.sh peer-approval-fixture.swift synthetic-audio.mjs peer-tls-interop.mjs
                 peer-tls-json.mjs peer-tls-service.mjs peer-tls-profile.mjs peer-tls-relay.mjs""".split()
    return [work/target, server, work/"protected-client", ROOT/"Vendor/ProtectedMedia.json",
            work/"shipment/contents.sha256", work/"rtc/iphonesimulator/LiveKitWebRTC.framework/LiveKitWebRTC",
            *(ROOT/"ProtectedMediaHarness/Integrated").glob("*"),
            *(ROOT/"ProtectedMediaHarness/Mandatory"/p for p in ("markers.mjs","receipts.mjs","relay.py")),
            *(ROOT/"scripts"/p for p in scripts), ROOT/"Backend/media.mjs", ROOT/"Backend/package-lock.json"]


def check_handoffs(row):
    """Reconcile both timing histograms with the ledger, including zero losses."""
    timing = row.get("timing")
    reason = "handoff times"
    require(isinstance(timing, dict) and set(timing) == {"all", "missing", "localOverlap", "lost"}, reason)
    for key, field in (("all", "sent"), ("missing", "unreceived")):
        counts = timing[key]
        require(isinstance(counts, dict) and set(counts) == {"before", "overlap", "after"}
                and all(type(n) is int and n >= 0 for n in counts.values())
                and sum(counts.values()) == row[field], reason)
    require(all(n <= timing["all"][label] for label, n in timing["missing"].items())
            and type(timing["localOverlap"]) is int and 0 <= timing["localOverlap"] <= row["sent"], reason)
    lost = timing["lost"]
    require(isinstance(lost, list) and len(lost) == row["unreceived"] and
            all(isinstance(frame, dict) and set(frame) == {"beforeNs", "afterNs"}
                and all(type(n) is int for n in frame.values())
                and frame["beforeNs"]+frame["afterNs"] <= 0 for frame in lost) and
            timing["missing"] == dict(before=sum(f["beforeNs"] > 0 for f in lost),
                                      overlap=sum(max(f.values()) <= 0 for f in lost),
                                      after=sum(f["afterNs"] > 0 for f in lost)), reason)


def receipts(report, group, mode, summary):
    rows = summary["totals"]
    expected = [(g, s) for g in range(1, 3 if mode in RECOVERED else 2) for s in (1, 2)]
    require([(r["g"],r["slot"]) for r in rows] == expected, "directions or generations")
    for row in rows:
        fields = ["encoded", "submitted", "droppedBeforePacer", "sent", "received", "inserted"]
        require(row["encoded"] == row["submitted"]+row["droppedBeforePacer"] and
                row["sent"] == row["received"] > row["inserted"] > 0, "delivery")
        # Check every generation, including the one retired before recovery.
        # This is a lower bound, independent of live authenticated probe counts.
        require(row["received"] >= row["inserted"] + 2 and
                (group != "observed" or row["withheld"] >= 2), "probe coverage")
        if group == "observed":
            fields += ["sealAttempts", "heldAtSource", "queueDrops", "gateRefusals", "sealed", "unsent",
                       "serverWrites", "withheld", "irregular", "unwritten", "unreceived", "captureCallbacks", "renderCallbacks"]
            require(row.get("captureCallbacks", 0) > 0 and row.get("renderCallbacks", 0) > 0, "callbacks")
            require(row["tailOnly"] is True and row["sealAttempts"] == row["gateRefusals"]+row["sealed"] and
                    row["heldAtSource"] > 0 and row["droppedBeforePacer"] ==
                    row["queueDrops"]+row["heldAtSource"]+row["gateRefusals"] and
                    row["submitted"] == row["sealed"] == row["unsent"]+row["sent"] and
                    row["sent"] == row["serverWrites"] == row["withheld"]+row["inserted"] and
                    row["irregular"] == row.get("unwritten") == row["unreceived"] == 0, "frame dispositions")
            check_handoffs(row)
            require(row["delivery"] == "complete", "handoff times")
            for field in ("sealUs", "openUs"):
                times = row[field]
                require(len(times) == 3 and all(type(t) is int for t in times) and 0 <= times[0] <= times[1] <= times[2], "timings")
                report[field].append(times)
        else:
            fields += ["ingress", "writes", "unobservedAtClose", "checkpoint", "afterCheckpoint"]
            require(row["submitted"] == row["sent"] == row["ingress"] == row["writes"] and
                    row["checkpoint"]+row["afterCheckpoint"] == row["sent"] and
                    row["checkpoint"] > 0 and row["unobservedAtClose"] == 0, "packaged delivery")
        require(all(type(row[k]) is int and row[k]>=0 for k in fields), "counts")
        report["frames"].update({key:row[key] for key in fields})
        report["frames"]["directions"] += 1
    blanks = summary["blanks"]
    require(set(blanks) == {"writes","failed"} and all(type(v) is int and v>=0 for v in blanks.values()),
            "server silence indicators")
    report["silenceIndicators"].update(blanks)


def verdict(mode, entries, lead):
    """Require each case's outcomes, including BOTH sides when both must stop."""
    other = "2" if lead == "1" else "1"
    remaining = list(entries)

    def take(tag, slot=None, allowed=None):
        for entry in remaining:
            if entry[0] != tag or (slot and entry[1:2] != [slot]):
                continue
            start = 2 if slot else 1
            if allowed is None and len(entry) != start:
                continue
            if allowed is not None and (len(entry) != start+1 or entry[-1] not in allowed):
                continue
            remaining.remove(entry)
            return entry[-1]
        require(False, mode+" "+tag)

    def refuse(slot, *causes):
        take("refusal", slot, {"refused-"+cause for cause in causes})

    if mode in BARRIERS | {"duplicate-receipt"}:
        sender = take("barrier", allowed={"1","2"})
        action = mode.split("-")[0]
        if action == "delay":
            take("duplex")
        else:
            refuse("2" if sender == "1" else "1", "stage" if action == "withhold" else "channel")
    elif mode == "token-before-watch":
        take("sdk-event", other)
        refuse(other, "room")
    elif mode in REFRESH:
        take("sdk-refresh", lead)
    elif mode in EVENTS:
        take("sdk-event", lead)
        refuse(lead, "media", "track", "room")
    elif mode in BASE | {"hold-receipt","markers"}:
        take("duplex")
    elif mode in {"close","pause","pause-close","alert","altered","truncated"}:
        if mode in {"altered","truncated"}:
            refuse(other, "channel")
            take("termination", allowed={"refused"})
        else:
            take("termination", allowed={"peerAlert" if mode=="alert" else "peerControlAndAlert"})
    elif mode in {"block","cut","mute","delete","takeover","replacement","paused-replacement","stall"}:
        for slot in "12":
            refuse(slot, "media", "track", "room")
        take("stopped")
    elif mode in {"block-main-lease", "block-main-progress", "shorter-preflight", "token-refresh-expiry"}:
        for slot in "12":
            refuse(slot, *(["media","expired"] if mode!="block-main-progress" else ["media"]))
        take("stopped")
    elif mode in {"expiry","wrong-recovery"}:
        for slot in "12":
            refuse(slot, *(["media","expired"] if mode=="expiry" else ["prefix"]))
    elif mode in {"redirect","wrong-identity"}:
        refuse(None, "sdk" if mode=="redirect" else "room")
    elif mode in {"cancel","busy-close","overlap"}:
        take("interrupted")
    elif mode in {"drop","interrupt"}:
        if mode=="drop":
            take("owner")
        else:
            refuse(lead, "interrupted")
        take("stopped")
    elif mode == "out-of-order":
        refuse(other, "recovery")
    else:
        cause = {"missing-receipt":"stage", "wrong-order":"stage", "delayed-release":"progress",
                 "eof":"channel", "revoke":"interrupted"}.get(mode, "grant")
        refuse(lead, cause)
    require(not remaining, mode+" extra verdict")


def positions(line, pair):
    prefix = line.split(maxsplit=4)
    require(len(prefix)==5 and prefix[2:4] == list(pair), "caller roles")
    decoder = json.JSONDecoder()
    rows, index = decoder.raw_decode(prefix[4])
    tail = prefix[4][index:].lstrip()
    sequence, index = decoder.raw_decode(tail)
    require(len(sequence)==2 and all(type(n) is int and n>0 for n in sequence) and
            tail[index:].strip().isdigit(), "terminal sequence")
    require(len(rows)==2 and all(len(row)==6 and all(type(n) is int and n>=0 for n in row)
                                for row in rows), "terminal counters")
    for sealed,sent,received,probes,inserted,_ in rows:
        require(sealed>=sent>2 and received>=probes+inserted and probes>=2 and inserted>0,
                "terminal progress")
    return rows


def record_close(report, pair, mode, rows):
    # Abrupt termination can race the pacer or transport. Keep both signs and
    # each sender separate. Only the two observer groups have a packet ledger.
    totals = report.setdefault("immediateClose", Counter())
    totals["duplexTrials"] += 1
    for i, (sealed, sent, received, _, inserted, _) in enumerate(rows):
        delta = sent - rows[1-i][2]
        totals.update(dict(sealed=sealed, sent=sent, received=received, inserted=inserted,
                           excessSeals=sealed-sent, excessSends=max(0,delta),
                           excessReceives=max(0,-delta)))
        if sealed!=sent or delta:
            report.setdefault("closeDifferences", []).append(
                dict(roles=pair, mode=mode, sender=i+1, excessSeals=sealed-sent, sendMinusReceive=delta))


def no_surplus(report):
    # These clients have no clocks, so missing receives are a record only.
    # Nothing explains a phone receiving more than its peer sent.
    require(not report.get("immediateClose", {}).get("excessReceives"), "receive surplus")


def read_role(report, group, pair, log):
    cases = CASES[group]
    lines = log.read_text().splitlines()
    require(lines and lines[-1] == f"trials {len(cases)} {pair[0]} {pair[1]}", group+" completion "+pair)
    read_trials(report, group, pair, lines[:-1], cases)


def read_permission(report, group, pair, words):
    # The previous callback binds capture only. Both current readings bind
    # each direction, including when a later marker misses a timing limit.
    require(group == "sdk" and len(words) == 8 and {words[1], words[2]} <= {"1", "2"} and
            words[3] in ("capture", "render") and words[4].isdecimal() and int(words[4]) > 0 and
            words[5] in ("unobserved", "closed", "capture", "render", "both") and
            set(words[5 if words[3] == "capture" else 6:]) <= {words[3], "both"}, "permitted sound")
    report.setdefault("permittedSound", []).append(" ".join([pair, *words[1:]]))


def read_markers(report, records, generations, *, measure_delays=False):
    """Each feed prints four measurement/callback pairs followed by two delays.

    A restart failure can measure late output separately. Source quality,
    label identity, order, minimum confidence and coverage always apply.
    """
    require(len(records) == 10*generations, "marker coverage")
    missed = False
    for g in range(generations):
        batch = records[g*10:g*10+10]
        seen = set()
        for words, callback in zip(batch[:8:2], batch[1:8:2]):
            require(len(words) == 7 and words[0] in ("source", "markers") and words[1] in ("1","2")
                    and words[2:5] == ["50","0","0"] and all(s.isdecimal() for s in words[5:])
                    and 4 <= int(words[6]) <= 19, "marker identity")
            tag, slot = words[:2]
            require((tag, slot) not in seen, "marker coverage")
            seen.add((tag, slot))
            side = "input" if tag == "source" else "samples"
            require(len(callback) == 5 and callback[:3] == ["callbackGapUs", slot, side]
                    and all(s.isdecimal() for s in callback[3:]) and int(callback[3]) > 0
                    and 686 <= int(callback[4]) <= 1500, "callback samples")
            report["maxCallbackUs"] = max(report["maxCallbackUs"], int(callback[3]))
            duration = int(words[5])
            require(duration % 10 == 0 and 50*int(words[6]) <= duration//10 <= int(callback[4]),
                    "marker identity")
            if not 6860 <= duration <= 7150:
                require(measure_delays and tag == "markers", "marker identity")
                missed = True
        for slot, words in zip("12", batch[8:]):
            require(len(words) == 5 and words[:3] == ["markerLatencyUs", str(g+1), slot],
                    "marker generations")
            require(all(s.isdecimal() for s in words[3:]), "marker delay")
            first, last = map(int, words[3:])
            if max(first, last) > 250000:
                require(measure_delays, "marker delay")
                missed = True
            report["firstUs"].append(first)
            report["lastUs"].append(last)
    return missed


def read_trials(report, group, pair, lines, cases):
    outcomes = {m:[] for m in cases}
    joined, measurements = [], []
    final_rows = {}
    for line in lines:
        words = line.split()
        require(len(words) >= 2, "log framing")
        tag, mode = words[:2]
        if tag in ("refusal", "stopped", "barrier", "sdk-event", "sdk-refresh", "termination", "duplex", "owner", "interrupted"):
            if tag == "owner":
                require(line == "owner disposal dropped true", "owner disposal")
                mode = "drop"
            if tag == "interrupted":
                require(len(words)==4 and words[3]=="ms" and 0<=int(words[2])<1500, "connection cancellation")
                mode = "busy-close" if mode=="close" else mode
            require(mode in cases, group+" unexpected scenario")
            outcomes[mode].append([tag] if tag in {"duplex","owner","interrupted"} else [tag,*words[2:]])
            if tag != "duplex":
                continue
            rows = positions(line, pair)
            # Markers before a duplex verdict belong to this trial. Generation
            # two cannot be covered by a second copy of the first generation.
            n = 0 if group in {"package","external"} else {"markers":1,"recover":2}.get(mode,0)
            read_markers(report, measurements, n)
            measurements.clear()
            if group in ("observed", "external"):
                # The independent totals have the *peer's* receiver data.
                require(mode in final_rows, "missing audit before final snapshot")
                for row in final_rows.pop(mode):
                    sender, receiver = rows[row["slot"]-1], rows[2-row["slot"]]
                    require(sender[:2] == [row["submitted"],row["sent"]] and
                            receiver[2] == row["received"] and receiver[4] == row["inserted"],
                            "terminal sender or receiver")
            else:
                record_close(report, pair, mode, rows)
        elif tag in ("audit", "external"):
            require((group,tag) in (("observed","audit"), ("external","external")), "observer mode")
            joined.append(mode)
            summary = json.loads(line.split(" ",2)[2])
            receipts(report, group, mode, summary)
            final_rows[mode] = summary["totals"][-2:]
        elif tag in ("markers", "source", "callbackGapUs", "markerLatencyUs"):
            measurements.append(words)
        elif tag == "permittedSound":
            read_permission(report, group, pair, words)
        else:
            raise SystemExit("Unknown log record in "+group+" "+pair)
    require(not final_rows and not measurements, "missing terminal snapshot")
    no_surplus(report)
    for mode, entries in outcomes.items():
        verdict(mode, entries, pair[0])
    require(sorted(joined) == (sorted(cases) if group in ("observed","external") else []), "audit coverage")
    report["trials"] += len(cases)


def span(values):
    return [min(values),max(values)]


def summarize(folder, group):
    report = {"evidenceSHA256":inventory(folder,group), "trials":0, "frames":Counter(),
              "silenceIndicators":Counter(), "maxCallbackUs":0, "firstUs":[], "lastUs":[],
              "openUs":[], "sealUs":[]}
    for pair in ROLES:
        read_role(report, group, pair, folder/(pair+".log"))
    report["receiverMarkers"] = len(report["firstUs"])*50
    for key in ("firstUs","lastUs"):
        if report[key]:
            report[key] = span(report[key])
    for key in ("openUs","sealUs"):
        if report[key]:
            report[key] = [span(col) for col in zip(*report[key])]
    return {k:v for k,v in report.items() if v}


def main(paths):
    require(len(paths) == len(CASES), "five complete groups")
    groups = {}
    for folder in paths:
        name = folder.name.split(".")[0]
        require(name in CASES and name not in groups and folder.parent == paths[0].parent, "group selection")
        groups[name] = summarize(folder, name)
    pins = json.loads((ROOT/"Vendor/ProtectedMedia.json").read_text())
    require(pins["distributionSHA256"] == digest(paths[0].parent/"shipment/contents.sha256"), "build")
    report = {"distributionSHA256":pins["distributionSHA256"],"groups":groups,
              "trials":sum(g["trials"] for g in groups.values()),
              "receiverMarkers":sum(g.get("receiverMarkers",0) for g in groups.values())}
    print(json.dumps(report, sort_keys=True, indent=2))


if __name__ == "__main__":
    main([Path(p).resolve() for p in sys.argv[1:]])
