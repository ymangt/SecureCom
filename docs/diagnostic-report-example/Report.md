# SecureCom · Offline review · 01234567 · revision 1

## 1. Outcome and coverage

- Call or microphone may still be active at cutoff. Stop Test does not hang up. Later changes are unknown.
- Evidence coverage · partial · expected launch inventory unavailable
- Recording evidence · no reviewed marker observations.
- Timing · 1 bounded exchange, 1 excluded. Overlapping ranges leave order uncertain unless a causal link resolves it.
- Call 1 · acacacacac · grant not established · end unknown

## 2. Environment

- iPhone A · fixture · OS 1.0 · build dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd · A/aaaaaaaaaa/1
- iPhone B · fixture · OS 1.0 · build dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd · B/bbbbbbbbbb/1
- Backend · fixture · Node 1.0 · build dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd · N/cccccccccc/1
- Analysis 2.0 · provider unknown · ordinary exchanges unless marked calibrate
- Challenge lifetime begins at issuance. The pair deadline begins with first acceptance. Token lifetime is separate. Enforcement may follow a deadline.

## 3. At a glance

- N/cccccccccc/5 · approved · iPhone A for slot 1 · room locked · deadline 1700000060105 · window 60000 ms

## 4. Call by call

- Call 1 · acacacacac · grant not established · end unknown
- Call creation outside available evidence.
- A/aaaaaaaaaa/2 · iPhone A attempted approval 111111111111111111111111 · authority accepted · client transport failure, no HTTP response · direct application unknown
- N/cccccccccc/4 · decision · iPhone A for slot 1 · required verified · optional unavailable
- N/cccccccccc/5 · approved · iPhone A for slot 1 · room locked · deadline 1700000060105 · window 60000 ms
- iPhone A application time unresolved.
- iPhone B applied matching state B/bbbbbbbbbb/5 via state B/bbbbbbbbbb/2 after 82–91 ms, including any polling wait.

## 5. Where time went

- Intervals overlap. Do not sum them. Signing includes construction and excludes key reads. HTTP includes scheduling. See analysis.json for every exchange.
- A/aaaaaaaaaa/2 → A/aaaaaaaaaa/3 · approve · 55 ms including 5 ms server work · timeout

## 6. Audio and termination

- A rising count on one track supports packet progress. Speech, the last audible sample and system microphone indicator require independent checks. Room deletion cannot prove old-token rejection.

## 7. Discrepancies

- A/aaaaaaaaaa/2 · iPhone A attempted approval 111111111111111111111111 · authority accepted · client transport failure, no HTTP response · direct application unknown. Check later state. A transport failure cannot locate a lost response.
- A/aaaaaaaaaa/3 · transport · timeout

## 8. Evidence quality

- iPhone A · 4 events through A/aaaaaaaaaa/4 · closed with 0 reported drops
- iPhone A · 0/4 aligned · median width unknown · widest unknown · oldest nearest sample unknown
- iPhone B · 6 events through B/bbbbbbbbbb/6 · closed with 0 reported drops
- iPhone B · 6/6 aligned · median width 7.01 ms · widest 7.076 ms · oldest nearest sample 180 ms
- Backend · 14 events through N/cccccccccc/14 · closed with 0 reported drops
- A/aaaaaaaaaa/1 uncalibrated
- A/aaaaaaaaaa/2 excluded · no response

## 9. Next investigation

- Reconcile missing launches and local files. Recover the original epoch and compare the next revision before attributing silence to a crash.
- Inspect A/aaaaaaaaaa/2 and its request or operation. Repeat with a delay at one boundary. Compare the backend decision and subsequent polling.
- Check N/cccccccccc/5 → B/bbbbbbbbbb/5. Compare the preceding poll wait with server handling. A short wait would argue against polling as the explanation.

## 10. References

- No reviewed frame anchors. Render callbacks cannot establish display time.
- A and B identify phones, N the backend. Each reference adds a recording epoch prefix and sequence. PTS means presentation timestamp. See reviewer.md for the full guide.

[reviewer.md](reviewer.md) · [manifest.json](manifest.json) · [summary.md](summary.md) · [timeline.txt](timeline.txt) · [analysis.json](analysis.json) · [A-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.ndjson](A-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.ndjson) · [B-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb.ndjson](B-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb.ndjson) · [N-cccccccccccccccccccccccccccccccc.ndjson](N-cccccccccccccccccccccccccccccccc.ndjson)
