// Offline only. No third-party dependencies, network calls or raw import passthrough.
import { createHash } from 'node:crypto';
import { realpathSync, lstatSync, readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { publish } from './report.mjs';
import { valid, exchanges } from '../Backend/evidence.mjs';

const ref = e => e.source + '/' + e.epoch.slice(0, 10) + '/' + e.seq;
const round = n => Math.round(n * 1000) / 1000;
const delta = (a, b) => round(b.ms - a.ms);
const check = ok => { if (!ok) throw Error('Invalid evidence'); };
const json = x => JSON.stringify(x, null, 2) + '\n';
const encode = events => events.map(e => JSON.stringify(e) + '\n').join('');
function read(path, limit) {
    const stat = lstatSync(path);
    const input=process.platform==='darwin'?resolve(path).replace(/^\/(tmp|var)\//,'/private/$1/'):resolve(path);
    check(input===realpathSync(path) && stat.isFile() && stat.nlink === 1 && stat.size <= limit && !realpathSync(path).includes('/Backend/private/'));
    return new TextDecoder('utf-8',{fatal:true}).decode(readFileSync(path));
}

export function parse(raw, warnings) {
    const lines = raw.split('\n');
    const tail = lines.pop();
    const events = [];
    for (const line of lines) {
        check(line.length < 2048);
        // A JSON syntax error can quote the offending bytes. All callers,
        // including the embedded collector, get the same bounded error.
        let e;
        try { e = JSON.parse(line); }
        catch { throw Error('Invalid evidence'); }
        check(valid(e) && !line.includes(String.fromCharCode(92)) && line.split(':').length === Object.keys(e).length+1);
        const prev = events.at(-1);
        if (prev) {
            check(e.v === prev.v && e.source === prev.source && e.epoch === prev.epoch && e.run === prev.run && prev.kind !== 'end');
            check(e.seq > prev.seq && e.ms >= prev.ms && e.kind !== 'begin');
            if (Math.abs(e.wall - prev.wall - delta(prev, e)) > 25) warnings.push(ref(e) + ' wall clock discontinuity');
        }
        const missing = e.seq - (prev?.seq ?? 0) - 1;
        if (missing) warnings.push(ref(e) + ' sequence gap ' + missing);
        events.push(e);
    }
    if (tail) warnings.push((events.length ? ref(events.at(-1)) : 'empty source') + ' truncated final line excluded');
    if (!events.length) { warnings.push('empty input, source unknown'); return events; }
    const first = events[0], last = events.at(-1);
    if (first.kind !== 'begin' || !first.build || !first.mode || !first.os) warnings.push(ref(first) + ' missing provenance');
    if (last.kind !== 'end') warnings.push(ref(last) + ' unclean ending, missing tail unknown');
    else if (last.drops !== 0) warnings.push(ref(last) + ' drops ' + (last.drops ?? 'unknown'));
    return events;
}

// Server minus phone monotonic time, in a specific pair of process epochs.
// Nonnegative path times bound the offset. Never assume half the RTT in each direction.
export function calibration({ linked, send, receipt, reply, response }) {
    if (!linked || !reply || !response || reply.seq <= receipt.seq || response.seq <= send.seq
        || reply.status !== response.status) return;
    const rtt = delta(send, response), service = delta(receipt, reply);
    const slack = 1 + rtt * 0.0002;
    if (service > rtt + slack || rtt > 10000) return;
    return { phone: send.epoch, server: receipt.epoch, refs: [send, receipt, reply, response].map(ref),
        at: send.ms, rtt, service, low: round(reply.ms - response.ms - slack), high: round(receipt.ms - send.ms + slack) };
}

function segments(files) {
    const map=new Map();
    for (const file of files) {
        let index=0;
        for (const [i,e] of file.entries()) {
            const prev=file[i-1];
            if (prev && (Math.abs(e.wall-prev.wall-delta(prev,e))>25 || delta(prev,e)>10000 ||
                (e.kind==='scene' && e.reason==='background') || (prev.kind==='scene' && prev.reason==='background'))) index++;
            map.set(e,index);
        }
    }
    return map;
}

function align(events, samples, warnings, parts) {
    const bounds = new Map();
    let gap = false, segment = 0;
    const local = samples.filter(s => s.phone === events[0].epoch).sort((a,b)=>a.at-b.at);
    let first = 0;
    for (const [i,e] of events.entries()) {
        segment = parts.get(e);
        if (e.source === 'N') {
            bounds.set(e, { server: e.epoch, low: e.ms, high: e.ms, segment, axis:segment });
            continue;
        }
        while (first < local.length && local[first].at < e.ms - 10000) first++;
        let low = -Infinity, high = Infinity, server, axis, ageMs = Infinity, conflict = false;
        for (let j = first; j < local.length && local[j].at <= e.ms + 10000; j++) {
            const s = local[j], drift = Math.abs(s.at - e.ms) * 0.0002;
            if (s.segment !== segment) continue;
            ageMs=Math.min(ageMs,Math.abs(s.at-e.ms));
            if (server && (server !== s.server || axis!==s.axis)) { conflict = true; break; }
            server = s.server; axis=s.axis;
            low = Math.max(low, s.low - drift);
            high = Math.min(high, s.high + drift);
        }
        if (!server || conflict || low > high) {
            if (!gap) warnings.push(ref(e) + (conflict || low > high ? ' conflicting clocks or restart' : ' uncalibrated'));
            gap = true;
        } else {
            gap = false;
            bounds.set(e, { server, low: Math.floor((low+e.ms)*1000)/1000, high: Math.ceil((high+e.ms)*1000)/1000, segment, axis, ageMs:round(ageMs) });
        }
    }
    return bounds;
}

function timeline(files, links, bounds, warnings) {
    const edges = new Map(), degree = new Map(), positions = new Set();
    function edge(a,b) {
        if (!a || !b) return;
        if (!edges.has(a)) edges.set(a, []);
        edges.get(a).push(b);
        degree.set(b, (degree.get(b) ?? 0) + 1);
    }
    for (const events of files) for (let i = 1; i < events.length; i++) edge(events[i-1], events[i]);
    for (const link of links) if (link.linked) {
        edge(link.send, link.receipt);
        edge(link.reply, link.response);
    }
    const all = files.flat(), ready = all.filter(e => !degree.has(e));
    const origins = new Map(files.map(([e]) => [e.epoch, e.wall - e.ms]));
    function hint(e) {
        const b = bounds.get(e);
        return b ? origins.get(b.server) + (b.low + b.high) / 2 : e.wall;
    }
    const ordered = [];
    while (ready.length) {
        ready.sort((a,b) => hint(a) - hint(b) || ref(a).localeCompare(ref(b), 'en'));
        const e = ready.shift(), b = bounds.get(e);
        const ambiguous = ready.some(other => {
            const c = bounds.get(other);
            return !b || !c || b.server !== c.server || b.axis !== c.axis || b.high >= c.low;
        });
        positions.add(e);
        ordered.push({ ref: ref(e), aligned: b, ambiguous });
        for (const next of edges.get(e) ?? []) {
            const c = bounds.get(next);
            if (b && c && b.server === c.server && b.axis === c.axis && c.high < b.low) warnings.push(ref(next) + ' time contradicts causal order');
            degree.set(next, degree.get(next) - 1);
            if (!degree.get(next)) ready.push(next);
        }
    }
    if (positions.size !== all.length) {
        warnings.push('causal cycle, cross-source links withheld');
        return timeline(files, [], bounds, warnings);
    }
    return ordered;
}

function recordings(frames, events, warnings, parts, notes) {
    check(Array.isArray(frames) && frames.length <= 1000);
    const result = [];
    for (const frame of frames) {
        check(Object.keys(frame).every(k => ['ref','ptsMs','segment','frameMs'].includes(k)));
        const event = events.get(frame.ref);
        check(event?.kind === 'marker' && Number.isFinite(frame.ptsMs) && frame.ptsMs >= 0 && frame.ptsMs <= 86400000
            && Number.isSafeInteger(frame.segment) && frame.segment >= 0);
        check(frame.frameMs == null || (Number.isFinite(frame.frameMs) && frame.frameMs>0 && frame.frameMs<=86400000));
        const offset = round(event.ms - frame.ptsMs);
        const prior = result.filter(x => x.epoch === event.epoch && x.segment === frame.segment);
        check(!result.some(x=>x.ref===frame.ref));
        check(!prior.length || (prior.at(-1).ptsMs < frame.ptsMs && prior.at(-1).seq < event.seq));
        result.push({ epoch: event.epoch, seq: event.seq, ...frame, offset, residualMs: round(offset - (prior[0]?.offset ?? offset)) });
    }
    for (const row of result) {
        if (result.filter(x => row.segment === x.segment && row.epoch === x.epoch).length < 2)
            warnings.push(row.ref + ' single anchor, drift unknown');
    }
    for (const row of result) {
        const group=result.filter(x=>x.epoch===row.epoch && x.segment===row.segment);
        const a=group[0], b=group.at(-1);
        if (group.length<3) { row.alignment='insufficient'; continue; }
        const scale=(events.get(b.ref).ms-events.get(a.ref).ms)/(b.ptsMs-a.ptsMs);
        const residual=x=>round(events.get(x.ref).ms-events.get(a.ref).ms-(x.ptsMs-a.ptsMs)*scale);
        row.scale=scale;
        row.projectedMs=round(events.get(a.ref).ms+(row.ptsMs-a.ptsMs)*scale);
        if (row!==a && row!==b) row.checkMs=residual(row);
        const split=parts.get(events.get(a.ref))!==parts.get(events.get(b.ref)) || notes.some(note=>{
            const event=events.get(note.ref);
            return ['systemUI','gap'].includes(note.code) && event?.epoch===a.epoch && event.seq>=a.seq && event.seq<=b.seq;
        });
        // A dropped or held frame cannot serve as a large tolerance for a weak fit.
        const continuous=group.every(x=>x.frameMs && x.frameMs<=100);
        row.alignment=!split && continuous && scale>0 && group.slice(1,-1).every(x=>Math.abs(residual(x))<=2*x.frameMs)
            ? 'supported':'unconfirmed';
        if (row===a && row.alignment!=='supported') warnings.push(a.ref+' recording alignment unconfirmed');
    }
    return result;
}

// A local ACCEPT describes one phone's observation. Require a second
// independent chain through the authenticated service for the same call.
// This describes the logs only. The device and provider checks are separate.
function attemptCoverage(files, links, warnings, applications) {
    const events = files.flat();
    const ids = new Set(events.filter(e => e.v===2 && e.call &&
        ['approvalSubmission','recordVerification','handshake','bilateralAccept','audioOff','approved']
            .includes(e.kind)).map(e=>e.call));
    const only = values => values.length===1 ? values[0] : undefined;
    const coverageGap = warnings.some(w=>/sequence gap|unclean|truncated|empty input|drops |missing provenance|missing source|inconsistent participant|conflicting snapshot|contradictory ordering|contradictory response status/.test(w));
    const forbidden = new Set(['permission','readiness','audioIntent','roomInit','connect','input','publish','engine',
        'engineWait','engineSwitch','firstPackets','sample','outgoing','incoming','tokenIssue','presence','open','audioRenewed',
        'roomReady','roomWait','firstProgress','prepare','reconnect']);
    return [...ids].map(call=>{
        const rows = events.filter(e=>e.call===call);
        const server = rows.filter(e=>e.source==='N');
        const created = only(server.filter(e=>e.kind==='created'));
        const decisions = server.filter(e=>e.kind==='approved');
        const grant = only(decisions.filter(e=>e.granted));
        const revoked = only(server.filter(e=>e.kind==='revoked'));
        const serverOK = created && grant && revoked && decisions.length===2 && decisions[0].granted===false &&
            created.seq<decisions[0].seq && decisions[0].seq<grant.seq && grant.seq<revoked.seq &&
            server.every(e=>e.epoch===grant.epoch) &&
            server.filter(e=>e.kind==='issued').length===2 && server.filter(e=>e.kind==='consumed').length===2;
        const media = events.some(e=>(!e.call || e.call===call) && (e.mic || e.live || e.input ||
            e.running || e.route==='token' || forbidden.has(e.kind)));
        const endpoints = ['A','B'].map(source=>{
            const phone = rows.filter(e=>e.source===source);
            const find = (kind, reason) => only(phone.filter(e=>e.kind===kind && (!reason || e.reason===reason)));
            const submission = find('approvalSubmission','submitted');
            const authority = find('authorityResult','confirmed');
            // The only permitted intermediate result is an uncertain POST
            // followed by reconciliation of the very same submission.
            const outcomes = phone.filter(e=>e.kind==='authorityResult');
            const records = [1,2].map(slot=>only(phone.filter(e=>e.kind==='recordVerification' &&
                e.slot===slot && e.reason==='success')));
            const start = find('handshake','started'), confirm = find('handshake','confirmed');
            const accepts = phone.filter(e=>e.kind==='bilateralAccept');
            const accept = only(accepts);
            const stop = find('attemptCanceled');
            const off = phone.filter(e=>e.kind==='audioOff');
            const operation = submission?.op;
            const belongs = e => e && e.epoch===submission?.epoch && e.op===operation;
            const requests = links.filter(x=>x.linked && x.send.source===source && x.send.call===call &&
                belongs(x.send) && x.receipt.epoch===grant?.epoch);
            const decision = only(requests.filter(x=>x.send.route==='approve' && x.group.some(e=>e.kind==='approved')));
            const slot = decision?.group.find(e=>e.kind==='auth')?.slot;
            const challenge = only(requests.filter(x=>x.send.route==='challenge' && x.response?.status===200 &&
                x.group.some(e=>e.kind==='auth' && e.slot===slot)));
            const issued = challenge?.group.find(e=>e.kind==='issued');
            const consumed = decision?.group.find(e=>e.kind==='consumed');
            const applied = event => phone.some(e=>e.epoch===submission?.epoch && applications.get(event)?.has(e) &&
                (event===grant ? e.granted && e.seq<start?.seq && e.required==='verified' && e.peerRequired==='verified' :
                    e.ended && e.seq>stop?.seq));
            const read = requests.filter(x=>x.send.route==='approvalRecord' && x.reply?.status===200 && x.response?.status===200 &&
                x.group.some(e=>e.kind==='recordServed' && e.slot===slot));
            const relay = route=>requests.some(x=>x.send.route===route && x.reply?.status===200 &&
                x.response?.status===200 && start?.seq<x.send.seq && x.response.seq<(accept ?? stop)?.seq &&
                x.group.some(e=>e.kind==='relay' && e.slot===slot && e.bytes>0 && e.seq>grant?.seq && e.seq<revoked?.seq));
            const coverage = !!(submission && stop && Number.isSafeInteger(stop.deadline) &&
                (stop.reason!=='expired' || stop.wall>=stop.deadline) &&
                [authority, ...outcomes, ...records, start, confirm, stop, ...off].every(belongs) &&
                (outcomes.length===1 || (outcomes.length===2 && outcomes[0].reason==='unknown' &&
                    outcomes[1]===authority && decision?.send.seq<outcomes[0].seq)) &&
                accepts.length<=1 && (!accept || belongs(accept)) && off[0]?.seq<challenge?.send.seq &&
                issued?.call===call && issued.challenge && issued.challenge===consumed?.challenge &&
                issued.seq<consumed.seq && issued.deadline===consumed.deadline &&
                challenge.response.seq<submission.seq && submission.seq<decision?.send.seq &&
                decision.send.seq<authority.seq && authority.seq<records[0].seq && records[0].seq<records[1].seq &&
                records[1].seq<start.seq && start.seq<confirm.seq && confirm.seq<stop.seq &&
                off.some(e=>start.seq<e.seq && e.seq<confirm.seq) &&
                // Immediate local revocation and then confirmed owner close.
                off.filter(e=>e.seq>stop.seq).length===2 && applied(grant) && applied(revoked) &&
                phone.some(e=>e.kind==='render' && e.fresh===true && e.mic===false && e.live===false && e.epoch===stop.epoch &&
                    e.seq>start.seq && e.seq<stop.seq) &&
                !phone.some(e=>e.reason==='failure' || e.reason==='denied' || (e.kind==='attemptCanceled' && e.reason==='timeout')) &&
                read.length===2 && read.every(x=>x.response.seq<records[0].seq) &&
                relay('relayPull') && relay('relayPush'));
            const success = !!(coverage && accept && confirm.seq<accept.seq && accept.seq<stop.seq &&
                off.some(e=>e.seq>accept.seq && e.seq<stop.seq));
            return {source,slot,coverage,accepted:success,checkpoint:accept && ref(accept),stop:stop && ref(stop)};
        });
        const complete = !coverageGap && !!serverOK && endpoints.every(e=>e.coverage) &&
            new Set(endpoints.map(e=>e.slot)).size===2;
        const count = endpoints.filter(e=>e.accepted).length;
        const verdict = media ? 'contradiction' : !complete ? 'incomplete' :
            count===2 ? 'bilateral' : count===1 ? 'one-sided' : 'unconfirmed';
        return {call,verdict,off:complete && !media,endpoints};
    });
}

export function merge(inputs, annotations = []) {
    const frames = Array.isArray(annotations) ? annotations : annotations.frames ?? [];
    const notes = Array.isArray(annotations) ? [] : annotations.notes ?? [];
    check(Array.isArray(notes) && notes.length <= 500);
    if (!Array.isArray(annotations)) check(Object.keys(annotations).every(k => ['frames','notes'].includes(k)));
    const warnings = [], files = [], epochs = new Set();
    check(inputs.length > 0 && inputs.length <= 64);
    const sizes=inputs.map(x=>Buffer.byteLength(x));
    check(sizes.every(x=>x<=32000000) && sizes.reduce((n,x)=>n+x,0)<64000000);
    for (const raw of inputs) {
        const file = parse(raw, warnings);
        if (!file.length) continue;
        const [e] = file;
        check(!epochs.has(e.epoch.slice(0,10)));
        epochs.add(e.epoch.slice(0,10));
        files.push(file);
    }
    check(files.length > 0);
    files.sort(([a],[b]) => ref(a).localeCompare(ref(b),'en'));
    const run = files[0][0].run;
    for (const [e] of files) check(e.run === run);
    for (const source of ['A','B','N']) if (!files.some(([e]) => e.source === source)) warnings.push('missing source ' + source);
    const all = files.flat(), events = new Map(all.map(e => [ref(e), e]));
    const links = exchanges(all), samples = [], delays = [], findings = [], approvals = [];
    const parts=segments(files), rejected=[], effects=[];
    const roles = new Map();
    for (const e of all) {
        if (e.kind === 'auth' && e.label && e.slot) {
            if ([...roles].some(([label,slot]) => (label === e.label) !== (slot === e.slot)))
                warnings.push(ref(e) + ' inconsistent participant binding');
            roles.set(e.label,e.slot);
        }
    }
    for (const x of links) {
        const { send, receipt, response, reply, transport, decision, reject, group } = x;
        if (response && reply && reply.status !== response.status) warnings.push(ref(group[0]) + ' contradictory response status');
        if (!x.linked) {
            warnings.push(ref(group[0]) + ' missing, mismatched or duplicate request link');
            if (send?.route === 'approve') {
                const client = response && response.epoch === send.epoch ? 'response' :
                    transport && transport.epoch === send.epoch ? 'transport' : 'unknown';
                approvals.push({ start:ref(send), authority:'unknown', client });
                findings.push(ref(send) + ' approval authority unknown, unlinked phone evidence ' + client);
            }
            continue;
        }
        const sample = calibration(x);
        if (sample && parts.get(send)===parts.get(response) && parts.get(receipt)===parts.get(reply))
            samples.push({...sample,segment:parts.get(send),axis:parts.get(receipt),route:send.route});
        else {
            rejected.push({start:ref(send),reason:sample?'segment boundary':response?'inconsistent timestamps or reply':'no response'});
            if (response) warnings.push(ref(send)+' inconsistent or incomplete exchange');
        }
        if (!reply || !group.some(e => e.kind === 'finish')) warnings.push(ref(receipt) + ' response finish unknown');
        if (!response && !transport) warnings.push(ref(send) + ' client completion unknown');
        delays.push({ route: send.route, start: ref(send), receipt: ref(receipt),
            serverMs: reply && delta(receipt,reply), elapsedMs: (response || transport) && delta(send,response ?? transport),
            outcome: response?.status ?? transport?.reason ?? 'unknown', end: (response || transport) && ref(response ?? transport) });
        if (send.route === 'approve') {
            const effect = group.find(e => e.kind === 'approved');
            approvals.push({ start: ref(send), authority: effect ? 'accepted' : reject ? 'rejected' : 'unknown',
                client: response ? 'response' : transport ? 'transport' : 'unknown',
                elapsedMs: (response || transport) && delta(send, response ?? transport) });
            findings.push([ref(send), effect ? 'required approval accepted ' + ref(effect) :
                reject ? 'rejected ' + ref(reject) : 'decision unknown',
                decision ? 'ML-DSA-65 ' + decision.required + ', P-256 ' + decision.optional : '',
                response ? 'phone received HTTP ' + response.status : transport ? 'phone transport failure ' + ref(transport) : 'phone result unknown'].join(' '));
        }
    }
    const bounds = new Map();
    for (const file of files) {
        for (const [e,b] of align(file,samples,warnings,parts)) bounds.set(e,b);
        const open = new Map(), previous = new Map(), started = new Map(), firstPackets = new Set();
        let lastPoll, lastMarker;
        const pending = new Set();
        for (const e of file) {
            if (e.kind === 'permission' && e.reason === 'started') started.set(e.op,e);
            if (e.kind === 'firstProgress' && started.has(e.op)) {
                const from=started.get(e.op);
                delays.push({stage:'permission to confirmed packet progress',start:ref(from),end:ref(e),elapsedMs:delta(from,e)});
            }
            if (e.kind === 'marker') lastMarker = e;
            if (e.kind === 'scene' && e.reason === 'background') lastMarker = undefined;
            if (e.kind === 'wait' && e.reason === 'poll') lastPoll = e;
            if (lastPoll && e.kind === 'send' && e.route === 'state' && !e.op) {
                delays.push({stage:'poll wait to next state request',start:ref(lastPoll),end:ref(e),elapsedMs:delta(lastPoll,e)});
                lastPoll = undefined;
            }
            if (e.kind === 'scene') lastPoll = undefined;
            if (e.kind === 'cleanupResult' && e.retryMs) pending.add(e.call);
            if (e.kind === 'cleanupStart') pending.delete(e.call);
            if (e.kind === 'receipt' && e.link !== 'linked') warnings.push(ref(e) + ' correlation ' + e.link);
            if (e.kind === 'discarded' || e.kind === 'reject' || e.kind === 'transport' || e.reason === 'unconfirmed')
                findings.push(ref(e) + ' ' + e.kind + ' ' + (e.reason ?? 'unknown'));
            const stage = { completed:'operation', stopped:'cancel', cleanupResult:'cleanupStart', resume:'wait' }[e.kind] ?? e.kind;
            const key = [stage, e.op, stage === 'cleanupStart' ? e.call : '', stage === 'permission' ? '' : e.attempt].join('/');
            if (['operation','cleanupStart'].includes(e.kind) || (e.kind === 'cancel' && e.reason === 'join') || (e.kind === 'wait' && e.reason === 'foreground')
                || (['readiness','prepare','roomInit','stopInput','permission','connect','publish','face','tokenIssue','reconnect'].includes(e.kind) && e.reason === 'started')) {
                open.set(key,e);
            } else if (open.has(key)) {
                const from = open.get(key);
                delays.push({ stage, start:ref(from), end:ref(e), elapsedMs:delta(from,e), outcome:e.reason });
                open.delete(key);
            }
            if (['incoming','outgoing'].includes(e.kind) && e.track != null && e.packets != null) {
                const key = [e.kind,e.op,e.call].join('/'), p = previous.get(key);
                if (e.packets > 0 && !firstPackets.has(key)) {
                    firstPackets.add(key);
                    const from = started.get(e.op);
                    if (from) delays.push({stage:'permission to first observed ' + e.kind + ' packets',
                        start:ref(from),end:ref(e),elapsedMs:delta(from,e)});
                }
                const state = !p ? 'baseline' : p.track !== e.track ? 'replacement' : e.packets < p.packets ? 'reset' :
                    p.sampleUs != null && e.sampleUs != null && e.sampleUs <= p.sampleUs ? 'same SDK sample' :
                    e.packets > p.packets ? 'progress' : !p.sampleUs || !e.sampleUs ? 'unchanged, sample age unknown' :
                    p.sampleUs === e.sampleUs ? 'same SDK sample' : 'plateau';
                if (state !== 'same SDK sample') findings.push(ref(e) + ' ' + e.kind + ' ' + state + ' ' + e.packets +
                    (e.sampleUs ? ' (wall minus SDK stamp ' + round(e.wall - e.sampleUs/1000) + ' ms, verify clock domain)' : ''));
                previous.set(key,e);
            }
        }
        for (const e of open.values()) warnings.push(ref(e) + ' incomplete ' + e.kind);
        for (const call of pending) warnings.push('pending cleanup ' + call);
        if (file.some(e => e.kind === 'marker') && !lastMarker) warnings.push(ref(file.at(-1)) + ' no marker after background');
    }
    const offsets = recordings(frames,events,warnings,parts,notes);
    const observations = notes.map(note => {
        check(events.has(note.ref) && ['heard','silent','micIndicatorOn','micIndicatorOff','systemUI',
            'gap','wifi','cellular','twoMicrophones','emptyRoom','accessRejected','accessAccepted'].includes(note.code));
        check(Object.keys(note).every(k => ['ref','code'].includes(k)));
        return { ref:note.ref, code:note.code };
    });
    const order = timeline(files,links,bounds,warnings);
    const contradictory=warnings.some(w=>w.includes('causal cycle') || w.includes('time contradicts causal order'));
    if (contradictory) {
        for (const row of order) if (!row.ref.startsWith('N/')) { delete row.aligned; row.ambiguous=true; }
        for (const e of all) if (e.source!=='N') bounds.delete(e);
        warnings.push('Cross-source time estimates withheld because of contradictory ordering');
    }
    const manifest = { version:1, run,
        calibration:'Node monotonic bounds. Nonnegative path delay, 1 ms slack and assumed 200 ppm relative drift within 10 s. Independent epochs.',
        recording:'Observed frame PTS plus offset gives local ms. Residual relative to first mark per segment. No presentation guarantee.',
        units:'ms, Unix wall, SDK sampleUs in microseconds, bytes, cumulative RTP packets',
        sources:files.map(file => {
            const [e] = file;
            return { source:e.source, epoch:e.epoch, build:e.build, imageUUID:e.imageUUID, version:e.version, mode:e.mode, os:e.os, count:file.length,
                clean:file.at(-1).kind === 'end', sha256:createHash('sha256').update(encode(file)).digest('hex') };
        }), warnings:warnings.sort() };
    const applications = new Map(), observedApplications = new Map();
    for (const e of all) if (e.kind === 'applied' && e.appliedRequest)
        applications.set(e.appliedRequest, applications.has(e.appliedRequest) ? null : e);
    for (const e of all) {
        if (!['approved','revoked','created'].includes(e.kind) || !e.call) continue;
        for (const source of ['A','B']) {
            const observations = links.filter(x => x.linked && x.receipt.epoch === e.epoch && x.send.source === source &&
                x.group.some(y => y.kind === 'snapshot' && y.seq > e.seq && y.call === e.call &&
                    (e.kind === 'revoked' ? y.ended : !y.ended && (e.kind === 'created' || y.granted === e.granted))));
            const applies = observations.flatMap(x => {
                if (!x.reply || x.response?.status !== 200) return [];
                const decoded = x.group.find(y => y.kind === 'decoded');
                const snapshot = x.group.find(y => y.kind === 'snapshot');
                const slot = x.group.find(y=>y.kind==='auth')?.slot;
                if (!decoded || !snapshot || !slot) return [];
                const applied = applications.get(decoded.req);
                if (!applied || applied.epoch !== decoded.epoch || applied.seq <= decoded.seq || applied.call !== e.call) return [];
                // The Node snapshot uses registration order. Phone fields are participant-relative.
                const signatures = ['required','optional','peerRequired','peerOptional'];
                const consistent = ['ended','granted','call','closure','removal'].every(k=>snapshot[k]===decoded[k])
                    && signatures.every((k,i)=>snapshot[signatures[slot===1 ? i : (i+2)%4]]===decoded[k])
                    && [...signatures,'ended','granted','call','closure','removal','local','peer','termination']
                        .every(k=>decoded[k]===applied[k]);
                if (!consistent) {
                    warnings.push(ref(applied)+' conflicting snapshot or application');
                    return [];
                }
                if (!observedApplications.has(e)) observedApplications.set(e,new Set());
                observedApplications.get(e).add(applied);
                return [applied];
            });
            const first = applies.filter(x => bounds.get(x)?.server === e.epoch && bounds.get(x)?.axis===parts.get(e)).sort((a,b) => bounds.get(a).low - bounds.get(b).low)[0];
            if (!first) {
                findings.push(ref(e) + ' ' + e.kind + ' to ' + source + ' application time unresolved');
                continue;
            }
            const b = bounds.get(first);
            if (b.high<e.ms || applies.some(x=>x!==first && x.epoch!==first.epoch && (!bounds.get(x) || bounds.get(x).low<=b.high))) {
                warnings.push(ref(e)+' uncertain application order'); continue;
            }
            effects.push({decision:ref(e),applied:ref(first),request:first.appliedRequest,
                low:Math.floor(Math.max(0,b.low-e.ms)),high:Math.ceil(b.high-e.ms)});
            findings.push(ref(e) + ' ' + e.kind + ' to ' + ref(first) + ' matching applied state [' +
                round(Math.max(0,b.low-e.ms)) + ', ' + round(b.high-e.ms) + '] ms including any polling wait');
        }
    }
    if (contradictory) effects.length=0;
    const lines = order.map(({ ref:id,aligned:b,ambiguous }) => {
        const { v, run, source, epoch, seq, wall, ms, kind, ...fields } = events.get(id);
        return [id, '+' + round(ms), b ? 'N/' + b.server.slice(0,10) + ' [' + b.low + ',' + b.high + ']' : 'unaligned',
            ambiguous ? '?' : '', kind, ...Object.entries(fields).sort().map(([k,v]) => k + '=' + v)].join(' ');
    });
    const attempts = attemptCoverage(files, links, warnings, observedApplications);
    const summary = ['# Review', all.length + ' events across ' + files.length + ' process epochs. ' +
        samples.length + ' four-timestamp exchanges. See reviewer.md for semantics and uncertainty.',
        '## Completeness', ...(warnings.length ? warnings : ['No detected gaps. Verify the expected process inventory.']),
        ...attempts.map(a=>'Peer acceptance · '+a.call.slice(0,10)+' · '+a.verdict+
            (a.off?' · Both endpoints reported audio off through stop.':' · Audio off through stop unconfirmed.')),
        '## Authority and observation', ...findings.filter(x => x.includes('matching applied') || x.includes('application time unresolved') || x.includes('approval')),
        '## Other observations to check', ...findings.filter(x => !x.includes('matching applied') && !x.includes('application time unresolved') && !x.includes('approval')), '', '## Local elapsed intervals (ms, overlapping, never add)',
        ...delays.sort((a,b) => (b.elapsedMs ?? 0) - (a.elapsedMs ?? 0)).slice(0,30).map(d =>
            [d.start, d.route ?? d.stage, d.elapsedMs ?? '?', d.end ?? '?', d.outcome ?? '', d.serverMs != null ? 'server interval ' + d.serverMs : ''].join(' ')),
        '', '## Recording anchors and separate operator observations',
        ...(offsets.length ? offsets.map(x => x.ref + ' segment ' + x.segment + ' offset ' + x.offset + ' ms, residual ' + x.residualMs + ' ms') :
            ['No reviewed recording anchors. Screen presentation unknown.']),
        ...observations.map(x => x.ref + ' operator reported ' + x.code),
        '', '## Limits', 'An attempted request can be missing from server evidence. Finish does not establish delivery.',
        'Render observations do not establish displayed frames. Packet progress cannot prove audible speech.',
        'Provider absence does not establish token invalidation. Check operator notes and original evidence.'];
    return { manifest, files, analysis:{ samples, rejected, effects, findings, approvals, attempts, delays, offsets, observations, order },
        timeline:'Local +ms, aligned Node epoch bounds in ms. ? marks a competing possible next event. Display order alone is not evidence.\n' + lines.join('\n') + '\n',
        summary:summary.filter(Boolean).map(line => line.startsWith('#') ? line : '- ' + line.trim()).join('\n') + '\n' };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
    try {
        const [out,...paths] = process.argv.slice(2);
        check(paths.length <= 65);
        const frames = paths.filter(p => p.endsWith('.json'));
        check(frames.length <= 1 && paths.every(p => p.endsWith('.ndjson') || frames.includes(p)));
        let size = 0;
        const inputs = paths.filter(p => p.endsWith('.ndjson')).map(p => {
            const data = read(p, 32000000);
            size += Buffer.byteLength(data);
            check(size < 64000000);
            return data;
        });
        const result = merge(inputs, frames.length ? JSON.parse(read(frames[0], 200000)) : []);
        publish(out,result);
        console.log(result.files.length + ' epochs, ' + result.manifest.warnings.length + ' warnings. Review summary.md and manifest.json.');
        if (result.manifest.warnings.length) process.exitCode = 2;
    } catch {
        console.error('Cannot validate or write export. Use a new output directory, one run, unique epochs and reviewed v1 or v2 files.');
        process.exitCode = 1;
    }
}
