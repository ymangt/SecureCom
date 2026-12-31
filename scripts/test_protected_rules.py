"""Check setup, End, restart and early sound on synthetic records. No simulator or service."""
from collections import Counter
from pathlib import Path
import runpy
from tempfile import TemporaryDirectory
import unittest

HERE = Path(__file__).resolve().parent
report = runpy.run_path(str(HERE/"report-protected-matrix.py"))
offer = runpy.run_path(str(HERE/"test-protected-offer.py"))
stops = runpy.run_path(str(HERE/"test-protected-stops.py"))
restart = runpy.run_path(str(HERE/"test-protected-restart.py"))


def row(*lost, tail=True, irregular=0, unwritten=0):
    frames = [dict(beforeNs=before, afterNs=after) for before, after in lost]
    return dict(timing=dict(lost=frames), tailOnly=tail, irregular=irregular, unwritten=unwritten)


def call(labels=50, longest=7000, last=50_000, received=890, verdict="duplex"):
    """One two-generation SDK call. The changed values belong to generation 1, phone 2."""
    lines = []
    for generation in ("1", "2"):
        for slot in ("1", "2"):
            changed = (generation, slot) == ("1", "2")
            lines += [f"source {slot} 50 0 0 7000 14", f"callbackGapUs {slot} input 15000 782",
                      f"markers {slot} {labels if changed else 50} 0 0 {longest if changed else 7000} 12",
                      f"callbackGapUs {slot} samples 15000 782"]
        lines += [f"markerLatencyUs {generation} 1 40000 {last if generation == '1' else 50_000}",
                  f"markerLatencyUs {generation} 2 40000 50000"]
    lines.append(f"{verdict} recover 2 2 [ [ 900, 900, 890, 4, 870, 16 ], [ 890, 890, {received}, 4, 870, 16 ] ] [ 9, 9 ] 31000")
    if verdict == "duplex":
        return lines+["trials 1 2 2"]
    return lines+["check stopped recover end [ 'closed', 'closed' ] ", "file:///rooms.mjs:1", "", "Error: marker sequence",
                  "    at trial (file:///rooms.mjs:1:1)", "", "Node.js v26.15.1"]


class SetupTests(unittest.TestCase):
    def test_refusal_needs_the_responders_checkpoint_once_after_retirement(self):
        with TemporaryDirectory() as scratch:
            log = Path(scratch)/"pending.log"
            for caller, peer in (("1","2"), ("2","1")):
                phases = [f"phase {caller} start handshake", f"phase {peer} start handshake",
                          f"phase {caller} wire confirming", f"phase {peer} wire accepting",
                          f"phase {caller} wire accepted", f"phase {peer} wire accepted",
                          f"phase {caller} grant matching", f"phase {peer} grant matching",
                          f"phase {caller} wire binding", f"phase {peer} wire tracking",
                          f"phase {peer} wire refused-timeout"]
                for stage in ("senderSource", "initialTransport"):
                    checkpoint = f"startup checkpoint {peer} {stage}"
                    def read(records):
                        log.write_text("\n".join([*phases, *records, "Error: refusal"]))
                        offer["verify_phases"](log, caller, "1", "pending",
                                               lambda suffix, value: value is None, refusal_stage=stage)
                    cause = "retirement cause 1"
                    read([cause, checkpoint])
                    for changed in ([cause], [checkpoint, cause], [cause, checkpoint, checkpoint],
                                    [cause, f"startup checkpoint {caller} {stage}"],
                                    [cause, f"startup checkpoint {peer} other"]):
                        with self.subTest(records=changed), self.assertRaisesRegex(SystemExit, "publisher order"):
                            read(changed)


class ImmediateStopTests(unittest.TestCase):
    def test_limits_at_the_boundary(self):
        for before, after, expected in ((400_000, -600_000, "explained"), (400_001, -600_000, "unexplained"),
                                        (-20_100_000, 20_000_000, "explained"), (-20_100_000, 20_000_001, "unexplained"),
                                        (-50, -50, "explained")):
            self.assertEqual(stops["delivery"](row((before, after))), expected)

    def test_every_missing_frame_counts(self):
        near, early = (1000, -2000), (9_000_000, -9_100_000)
        self.assertEqual(stops["delivery"](row()), "complete")
        self.assertEqual(stops["delivery"](row(near, near)), "explained")
        self.assertEqual(stops["delivery"](row(early, near)), "unexplained")
        self.assertEqual(stops["delivery"](row(near, tail=False)), "unexplained")

    def test_server_writes(self):
        near = (1000, -2000)
        self.assertEqual(stops["delivery"](row(near, irregular=1, unwritten=1)), "explained")
        self.assertEqual(stops["delivery"](row(near, irregular=1)), "unexplained")
        self.assertEqual(stops["delivery"](row(irregular=1)), "unexplained")

    def test_unwritten_tail_still_needs_the_other_server_writes(self):
        callbacks = [dict(captureCallbacks=2, renderCallbacks=3)]
        endpoints = [dict(generation=1, callbacks=callbacks, final=[5, 5, 4, 2, 2, 0]) for _ in range(2)]
        counts = dict(before=4, overlap=1, after=0)
        missing = dict(before=0, overlap=1, after=0)
        record = row((-1100, -2600), irregular=1, unwritten=1)
        record["timing"].update(all=counts, missing=missing, localOverlap=1)
        record.update(g=1, captureCallbacks=2, renderCallbacks=3, encoded=5, droppedBeforePacer=0,
                      heldAtSource=0, queueDrops=0, sealAttempts=5, gateRefusals=0, submitted=5, sealed=5,
                      unsent=0, sent=5, serverWrites=4, received=4, inserted=2, withheld=2, unreceived=1,
                      delivery="explained")
        rows = [dict(record, slot=slot) for slot in (1, 2)]
        stops["inspect"](rows, endpoints)
        for writes in (0, 3, 5, 6):
            with self.subTest(writes=writes), self.assertRaisesRegex(SystemExit, "stop accounting"):
                stops["inspect"]([dict(rows[0], serverWrites=writes), rows[1]], endpoints)

    def test_both_distances_stay_visible_even_inside_the_stop(self):
        text = stops["describe"](row((400_000, -520_003), (-670_000, -9)))
        for number in ("400000", "-520003", "-670000", "-9"):
            self.assertIn(number, text)

    def test_missing_times_cannot_contradict_delivery_or_move_between_categories(self):
        timing = dict(all=dict(before=2, overlap=1, after=0), missing=dict(before=1, overlap=0, after=0),
                      localOverlap=0, lost=[dict(beforeNs=12, afterNs=-20)])
        entry = dict(sent=3, unreceived=1, timing=timing)
        report["check_handoffs"](entry)
        for change in (dict(unreceived=0), dict(timing=timing | dict(lost=[])),
                       dict(timing=timing | dict(localOverlap=4)),
                       dict(timing=timing | dict(missing=dict(before=0, overlap=1, after=0))),
                       dict(timing=timing | dict(lost=[dict(beforeNs=20, afterNs=-12)]))):
            with self.subTest(change=change), self.assertRaisesRegex(SystemExit, "handoff times"):
                report["check_handoffs"](entry | change)

    def test_planned_coverage_matches_the_case_list(self):
        found = {arm: [0, 0] for arm in stops["ARMS"]}
        names = []
        for arm, _, mode, log in stops["jobs"](Path("runs")):
            found[arm][0] += 1
            found[arm][1] += 4 if mode in report["RECOVERED"] else 2
            names.append(log.name)
        self.assertEqual({arm: tuple(n) for arm, n in found.items()}, stops["COVERAGE"])
        self.assertEqual(len(names), len(set(names)))


class RestartTests(unittest.TestCase):
    def test_elapsed_time_catches_a_pause_shared_by_both_phones(self):
        def timed(source, receiver):
            rows = []
            for line in call(last=150_640):
                if line.startswith("markerLatencyUs 1 1 "):
                    line = "markerLatencyUs 1 1 33346 150640"
                    rows.append(f"markerSpanUs 1 1 {source} {receiver}")
                elif line.startswith("markerLatencyUs "):
                    rows.append(line.replace("markerLatencyUs", "markerSpanUs").replace("40000 50000", "6990000 7000000"))
                rows.append(line)
            return rows

        # The detector saw 50 labels in order. Both clocks paused and the
        # receiver was close enough to the late source to pass both delays.
        slow = timed(8_357_079, 8_474_373)
        self.assertEqual(restart["classify"]([s for s in slow if not s.startswith("markerSpanUs ")], 0), "passed")
        for source, receiver in [(6_860_000, 6_977_294), (7_032_706, 7_150_000)]:
            with self.subTest(source=source):
                self.assertEqual(restart["clocked_call"](timed(source, receiver), 0), "passed")
        for records in [slow, timed(6_859_999, 6_977_293), timed(7_032_707, 7_150_001)]:
            with self.subTest(records=records[8]), self.assertRaisesRegex(SystemExit, "elapsed playback"):
                restart["clocked_call"](records, 0)

    def test_clocks_must_match_the_latency_of_each_direction_and_generation(self):
        rows = []
        for line in call():
            if line.startswith("markerLatencyUs "):
                rows.append(line.replace("markerLatencyUs", "markerSpanUs").replace("40000 50000", "6990000 7000000"))
            rows.append(line)
        self.assertEqual(restart["clocked_call"](rows, 0), "passed")
        for bad in (call(), rows[:8]+rows[9:], rows[:8]+[rows[8]]+rows[8:],
                    rows[:8]+[rows[10]]+rows[9:], rows[:8]+[rows[20]]+rows[9:],
                    rows[:8]+[rows[8]+" 0"]+rows[9:],
                    rows[:8]+[rows[8].replace("6990000", "6990001")]+rows[9:],
                    rows[:8]+[rows[8].replace("6990000", "-1")]+rows[9:]):
            with self.subTest(row=bad[8]), self.assertRaises(SystemExit):
                restart["clocked_call"](bad, 0)

    def test_order_and_calls(self):
        kinds = [kind for _, kind, name in restart["CALLS"] if name == "next"]
        self.assertEqual(kinds, ["waited", "immediate"]*4)
        self.assertEqual(len(restart["CALLS"]), 17)

    def test_complete_call(self):
        self.assertEqual(restart["classify"](call(), 0), "passed")
        for change in (dict(labels=49), dict(longest=7160), dict(last=250_001)):
            with self.subTest(change=change), self.assertRaises(SystemExit):
                restart["classify"](call(**change), 0)

    def test_only_playback_can_be_recorded(self):
        late = call(longest=7330, last=374_792, verdict="playback")
        self.assertEqual(restart["classify"](late, 1), "playback")
        self.assertEqual(restart["timing"](late)["lastUs"], [374_792, 50_000, 50_000, 50_000])
        listed = late[:2]+["unmatched marker ordinals / duration in blocks [", "  [ 29, 27, 448 ],", "]"]+late[2:]
        self.assertEqual(restart["classify"](listed, 1), "playback")

    def test_a_timing_miss_cannot_hide_other_failures(self):
        late = call(longest=7400, last=487_502, verdict="playback")
        for old, new in [
            ("markers 2 50 0 0 7400", "markers 2 52 0 2 7400"),
            ("markers 2 50 0 0", "markers 2 49 0 0"),
            ("markers 2 50 0 0", "markers 2 50 1 0"),
            ("markers 2 50 0 0", "markers 2 50 0 2"),
            ("source 1 50 0 0 7000", "source 1 50 0 0 7330"),
            ("source 2 50", "source 2 49"),
            ("markers 2 50", "markers 1 50"),
            ("markerLatencyUs 2 1", "markerLatencyUs 1 1"),
            ("markerLatencyUs 1 2", "markerLatencyUs 1 1"),
            ("40000 487502", "-1 487502"),
            ("input 15000 782", "input 15000 0"),
            ("samples 15000", "input 15000"),
            ("samples 15000", "samples invalid"),
            ("Error: marker sequence", "extra failure\nError: marker sequence"),
        ]:
            with self.subTest(new=new):
                self.assertIn(old, "\n".join(late))
                self.assertEqual(restart["classify"]([s.replace(old,new) for s in late], 1), "failed")
        self.assertEqual(restart["classify"](call(verdict="playback"), 1), "failed")

    def test_receiver_duration_evidence_is_bound_to_a_real_label(self):
        lines = call(verdict="playback")
        prefix = "unmatched marker ordinals / duration in blocks "
        def check(detail):
            return restart["classify"](lines[:2]+[prefix+detail]+lines[2:], 1)
        self.assertEqual(check("[ [ 29, 25, 447 ] ]"), "playback")
        for detail in ("[]", "[ [ 3, 10, 468 ] ]", "[ [ 51, 28, 400 ] ]", "[ [ 29, 25, 782 ] ]",
                       "[ [ 29, 25, 447 ], [ 29, 25, 475 ] ]", "[ 1", "unknown"):
            with self.subTest(detail=detail):
                self.assertEqual(check(detail), "failed")
        self.assertEqual(restart["classify"]([prefix+"[ [ 29, 25, 447 ] ]"]+lines, 1), "failed")

    def test_timing_failure_keeps_sound_and_close_checks(self):
        lines = call(last=300_000, verdict="playback")
        sound = "permittedSound 1 2 render 1 closed both both"
        self.assertEqual(restart["classify"]([sound]+lines, 1), "playback")
        for invalid in (sound.replace("render", "capture"), sound.replace("both both", "closed both"),
                        sound.replace("1 2", "1 3"), sound.replace("1 2", "3 2"), sound+" other"):
            with self.subTest(invalid=invalid):
                self.assertEqual(restart["classify"]([invalid]+lines, 1), "failed")
        summary = restart["timing"]([sound]+lines)
        self.assertEqual(summary["sendMinusReceive"], [10, 0])
        self.assertEqual(summary["permittedSound"], [sound])
        self.assertEqual(summary["orderErrors"], [0]*4)

    def test_generations_cannot_pool_measurements(self):
        def swap_receivers(lines):
            # Each receiver still has its own callback and two readings in
            # total, but one generation saw phone 2 twice and the other saw 1 twice.
            lines[2:4], lines[16:18] = lines[16:18], lines[2:4]
            return lines

        with self.assertRaises(SystemExit):
            restart["classify"](swap_receivers(call()), 0)
        late = call(last=300_000, verdict="playback")
        self.assertEqual(restart["classify"](late, 1), "playback")
        self.assertEqual(restart["classify"](swap_receivers(late), 1), "failed")

    def test_other_failures_still_block(self):
        late = call(longest=7330, verdict="playback")
        fence = "startup fence 1 invalid-earlyRender closed closed closed"
        for lines, status in ((late[:-7]+["Error: refusal"], 1), ([fence]+late, 1), (late, 134), (late[1:], 1),
                              ([s.replace("marker sequence", "terminal") for s in late], 1),
                              (call(longest=7330, received=901, verdict="playback"), 1),
                              (["startup checkpoint 2 attachment", "Error: refusal"], 1), ([], 1)):
            with self.subTest(lines=lines[-3:], status=status):
                self.assertEqual(restart["classify"](lines, status), "failed")

    def test_only_a_call_made_at_once_is_excused(self):
        judge = restart["judge"]
        for kind, name in (("waited", "first"), ("waited", "next"), ("immediate", "next")):
            self.assertEqual([judge(kind, name, r) for r in ("passed", "playback", "failed")],
                             ["passed", "failed", "failed"])
        for kind, label in (("immediate", "deferred to v0.6 phones"), ("new", "preparation")):
            self.assertEqual([judge(kind, "first", r) for r in ("passed", "playback", "failed")],
                             [label+", limits met", label+", limits missed", "failed"])

    def test_quiet_start(self):
        state = dict(bootedSimulators=0, builders=[], acPower=True, idlePercent=80.0)
        self.assertTrue(restart["is_quiet"](state))
        for change in (dict(bootedSimulators=1), dict(builders=["ninja"]), dict(acPower=False), dict(idlePercent=79.9)):
            self.assertFalse(restart["is_quiet"](state | change))


class EarlySoundTests(unittest.TestCase):
    def read(self, line, group="sdk"):
        data = dict(firstUs=[], lastUs=[], maxCallbackUs=0, trials=0, frames=Counter())
        report["read_trials"](data, group, "22", [line, *call()[:-1]], {"recover"})
        return data["permittedSound"]

    def test_permitted_sound_is_recorded(self):
        for line in ("permittedSound 1 2 render 22 both both both", "permittedSound 2 1 capture 1 capture both both",
                     "permittedSound 1 2 render 1 capture both both", "permittedSound 1 2 render 1 unobserved render both"):
            self.assertEqual(self.read(line), ["22 "+line.split(" ", 1)[1]])

    def test_other_sound_is_refused(self):
        for line in ("permittedSound 1 2 capture 1 closed both both", "permittedSound 1 2 capture 1 render both both",
                     "permittedSound 1 2 render 1 both capture both", "permittedSound 1 2 render 1 both both closed",
                     "permittedSound 1 2 render 1 invalid both both",
                     "permittedSound 1 2 capture 1 both both unobserved", "permittedSound 1 2 render 0 both both both",
                     "permittedSound 1 2 render 1 both both"):
            with self.subTest(line=line), self.assertRaises(SystemExit):
                self.read(line)
        with self.assertRaises(SystemExit):
            self.read("permittedSound 1 2 render 1 both both both", "direct")

    def test_receive_surplus_is_refused(self):
        with self.assertRaises(SystemExit):
            restart["classify"](call(received=901), 0)


if __name__ == "__main__":
    unittest.main()
