import { requireOK } from '../DiagnosticsCollector/private.mjs';
import { pausedCounter } from './release-acceptance.mjs';

// Preserve the clock-aligned intervals. Screen queries cover different instants
// and cannot fill missing app timestamps (including both sides of Standard).
export function timingEvidence({test,scenario,variant,confirmationMs},metrics) {
    const row=label=>metrics.find(r=>r.label==='Call 1 · '+label);
    const app=variant==='instrumented'?{}:null, backend={}, screen={}, missing=[];
    const both=['A','B'];
    const grades=[];
    function pair(target,name,label,sources=both) {
        if (!target) return;
        const r=row(label);
        target[name]=both.map((source,i)=>{
            if (!sources.includes(source)) return null;
            const value=target===screen?r?.quality?.[i]:r?.[source.toLowerCase()];
            if (target===screen) grades.push(value);
            else if (value==null) missing.push(name+'.'+source);
            return value??null;
        });
    }
    if (scenario==='E') {
        backend.decline=row('creation to decline')?.a;
    } else {
        backend.finalApproval=row('final approval on backend')?.a;
        pair(app,'published','grant to mic published');
        pair(app,'incoming','grant to incoming audio');
        pair(app,'live','grant to Live update');
        pair(screen,'live','grant to observed Live');
        if (['B','D','F'].includes(scenario)) {
            const survivor=scenario==='D'?['B']:['A'];
            pair(app,'pause','backend link loss to paused mic',survivor);
            pair(screen,'pause','loss to observed mic pause',survivor);
        }
        if (['B','D'].includes(scenario)) {
            backend.renewalMs=confirmationMs;
            pair(app,'rejoin','rejoin request to Live update');
            pair(screen,'rejoin','rejoin request to observed Live');
        }
        pair(app,'micStopped','revocation to mic stopped',scenario==='F'?['A']:both);
    }
    pair(app,'ready','revocation to enabled call control');
    pair(screen,'idle','revocation to observed idle');
    for (const [name,value] of Object.entries(backend)) if (value==null) missing.push('backend.'+name);
    const screenStatus=grades.some(x=>!['Bounded','Delayed'].includes(x))?'incomplete':
        grades.includes('Delayed')?'delayed':'bounded';
    return {test,scenario,variant,backend,app,missing,screen,screenStatus};
}

// Infer the path from the recorded actor, terminations and process lifetimes.
// The caller compares this independently with its planned scenario.
export function scenarioFor(created,end,data) {
    const lost=data.segments.filter(s=>s.processLost);
    if (end.termination==='declined') {
        requireOK(created.slot===1 && !lost.length,'unexpected-decline');
        return 'E';
    }
    if (!lost.length) return created.slot===1?'A':'C';
    const [first]=lost;
    requireOK(lost.length===1 && first.source===(created.slot===1?'A':'B'),'unexpected-process-loss');
    if (created.slot===1) return 'D';
    return first.processLost<end.wall && data.segments.some(s=>s.source==='B' && s.start>end.wall)?'F':'B';
}

// A tokenIssue has no actor field. Attribute it only through the server operation.
export function tokenSlot(backend,grant,token) {
    const auth=backend.filter(e=>e.kind==='auth' && e.epoch===token.epoch && e.op===token.op);
    requireOK(token.op && token.route==='token' && token.epoch===grant.epoch && token.call===grant.call &&
        token.ended===false && auth.length===1 && auth[0].route==='token' && [1,2].includes(auth[0].slot) &&
        grant.seq<auth[0].seq && auth[0].seq<token.seq,'unattributed-token');
    return auth[0].slot;
}

export function verifyEndedAway({files,backend,grant,end,data,historical=false}) {
    const survivor=files.find(f=>f[0].source==='A');
    const old=data.segments.find(s=>s.source==='B' && s.processLost);
    const reopened=data.segments.find(s=>s.source==='B' && !s.processLost);
    const tokens=backend.filter(e=>e.kind==='tokenIssue' && e.reason==='success');
    requireOK(grant.wall<old?.processLost && old.processLost<end.wall && end.wall<reopened?.start,
        'unexpected-return');
    if (backend.some(e=>e.kind==='tokenIssue' && e.wall>=old.processLost))
        return {status:'fail',issue:'token-after-loss'};
    requireOK(tokens.length===2 && tokens.every(e=>e.call===grant.call && e.wall<old.processLost),
        'missing-initial-tokens');
    if (!historical && new Set(tokens.map(e=>tokenSlot(backend,grant,e))).size!==2)
        return {status:'fail',issue:'duplicate-token-actor'};
    for (const source of ['A','B']) {
        const initial=files.find(f=>f[0].source===source && f[0].epoch!==reopened.epoch);
        requireOK(initial?.some(e=>e.kind==='firstProgress' && e.reason==='confirmed' &&
            e.call===grant.call && e.wall<old.processLost),'missing-audio-confirmation');
    }
    const pauses=survivor.filter(e=>e.kind==='peerPause' && e.reason==='confirmed');
    const stop=survivor.find(e=>e.kind==='tap' && e.reason==='end');
    const [pause]=pauses;
    requireOK(pauses.length===1 && pause.call===grant.call && stop?.call===grant.call && pause.seq<stop.seq,
        'missing-pause-or-hangup');
    if (pause.mic || survivor.some(e=>e.seq>pause.seq && (e.mic || e.live || e.input ||
        e.kind==='peerResume' || e.kind==='publish' ||
        (e.kind==='input' && ['started','success'].includes(e.reason)))))
        return {status:'fail',issue:'audio-after-pause'};
    requireOK(pause.mic===false,'missing-mic-state');
    const samples=survivor.filter(e=>e.seq>pause.seq && e.seq<stop.seq && e.kind==='outgoing');
    return {endedBeforeRelaunch:true,...pausedCounter(pause,stop,samples)};
}
