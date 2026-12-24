// Recompute comparable windows from verified local revisions, including older reports.
// Never change a revision or use the private operator notes as timing evidence.
import { homedir } from 'node:os';
import { join } from 'node:path';
import { readdirSync } from 'node:fs';
import { hex, regular, requireOK } from '../DiagnosticsCollector/private.mjs';
import { readPerformance } from '../DiagnosticsCollector/review.mjs';

import { acceptance, pausedCounter } from './release-acceptance.mjs';

import { limitsFor } from './campaign-limits.mjs';
import { scenarioFor, timingEvidence, tokenSlot, verifyEndedAway } from './campaign-evidence.mjs';
import { intactInventory, ordered, renewalOrder } from './assertions-v3.mjs';

const args=process.argv.slice(2);
const expanded=args.includes('--expanded');
const historical=args.includes('--historical') || (!expanded && !args.includes('--v3'));
const readerVersion=historical?2:3;
const root=process.env.SC_LIBRARY ?? join(homedir(),'Library/Application Support/SecureCom Diagnostics');
// A force-quit experiment must prove that the returning publication, not
// delayed traffic on the old one, preceded the request to restore input.
// Keep this optional when reading historical reports with older telemetry.
function verifyRecovery(files,data,analysis,grant,returningSource) {
    const phone=files.find(f=>f[0]?.source===(returningSource==='B'?'A':'B'));
    const epoch=data.segments.find(s=>s.source===returningSource && !s.processLost)?.epoch;
    const returning=files.find(f=>f[0]?.epoch===epoch);
    const only=(events,kind,reason)=>{
        const found=events.filter(e=>e.kind===kind && e.reason===reason);
        requireOK(found.length===1,'ambiguous-'+kind);
        return found[0];
    };
    const pause=only(phone,'peerPause','confirmed');
    const resume=only(phone,'peerResume','confirmed');
    const published=only(returning,'publish','success');
    const held=phone.filter(e=>e.seq>pause.seq && e.seq<resume.seq);
    const clock=e=>analysis.order.find(x=>x.ref===e.source+'/'+e.epoch.slice(0,10)+'/'+e.seq)?.aligned;
    const peer=clock(published);
    if (!historical) {
        for (const event of held.filter(e=>e.kind==='input' && e.reason==='started')) {
            const input=clock(event);
            if (peer?.server===grant.epoch && input?.server===grant.epoch &&
                peer.axis===input.axis && ordered(peer,input)==='fail')
                return {status:'fail',issue:'input-before-publication'};
        }
    }
    const start=only(held,'input','started'), input=clock(start);
    requireOK([pause,resume,published].every(e=>e.call===grant.call) &&
        pause.mic===false && resume.mic===true && !held.some(e=>e.mic===true) &&
        peer?.server===grant.epoch && input?.server===grant.epoch &&
        (historical ? peer.high<input.low : peer.axis===input.axis && ordered(peer,input)==='pass'),
        'unproven-publish-before-resume');
    const old=phone.findLast(e=>e.kind==='incoming' && e.seq<pause.seq && e.track);
    const reads=held.filter(e=>e.kind==='incoming' && e.seq<start.seq);
    const track=reads.at(-1)?.track;
    requireOK(old && track && old.track!==track,'unproven-replacement-track');
    let last,first,confirmed;
    for (const e of reads) {
        if (e.track!==track || e.streams!==1 || !Number.isFinite(e.sampleUs) || !Number.isFinite(e.packets)) {
            last=first=confirmed=undefined;
            continue;
        }
        if (last && e.sampleUs<=last.sampleUs) continue;
        if (last && e.packets<last.packets) first=confirmed=undefined;
        if (last && e.packets>last.packets) {
            if (!first || e.sampleUs-first.sampleUs>2_000_000) first=e;
            else if (e.sampleUs-first.sampleUs>=100_000) confirmed=e;
        }
        last=e;
    }
    requireOK(confirmed && held.some(e=>e.kind==='applied' && e.call===grant.call && e.fresh &&
        e.granted && !e.ended && e.seq>confirmed.seq && e.seq<start.seq),'missing-recovery-proof');
    const sent=held.filter(e=>e.kind==='outgoing' && e.seq<start.seq);
    return {replacementProgress:true,refreshedGrant:true,...pausedCounter(pause,start,sent)};
}

function readTrial(id,timing) {
    const dir=join(root,id);
    const run=JSON.parse(regular(join(dir,'run.json')));
    requireOK(run.run===id && run.stop && run.profile.mode==='simulator','not-stopped');
    const rev=run.revisions.findLast(x=>!x.deleted);
    requireOK(rev && /^[\w.-]+$/.test(rev.out) && !rev.out.startsWith('.'),'missing-revision');
    const {manifest:m,data,files,metrics,analysis}=readPerformance(dir,rev);
    requireOK(!analysis.rejected.some(e=>e.reason==='clock'),'clock-discontinuity');
    const variant=m.configuration.variant;
    requireOK(['standard','instrumented'].includes(variant) && run.profile.variant===variant &&
        data.variant===variant && data.run===id && m.run===id && m.calls===1 &&
        m.configuration.image===run.profile.image && m.test===run.number,'wrong-trial');
    requireOK(files.every(rows=>rows.every((e,i)=>e.seq===i+1 && !e.drops)),'invalid-sequence');
    const backend=files.flat().filter(e=>e.source==='N');
    const one=(kind,condition=()=>true)=>{
        const items=backend.filter(e=>e.kind===kind && condition(e));
        requireOK(items.length===1,'ambiguous-'+kind);
        return items[0];
    };
    const created=one('created'), end=one('revoked');
    const scenario=expanded || !historical ? scenarioFor(created,end,data) : (created.slot===2?'B':'A');
    requireOK(expanded || ['A','B'].includes(scenario),'unexpected-scenario');
    const declined=scenario==='E', rejoin=['B','D'].includes(scenario);
    const returningSource=scenario==='D'?'A':'B';
    const loss=rejoin || scenario==='F';
    const grant=declined ? undefined : one('approved',e=>e.granted);
    const endedBy=one('auth',e=>e.op===end.op && e.epoch===end.epoch);
    requireOK([1,2].includes(created.slot) && endedBy.slot===3-created.slot,'wrong-hangup');
    if (expanded || !historical) {
        requireOK((['A','B'].includes(scenario) || variant==='instrumented') &&
            end.route==='hangup' && endedBy.route==='hangup','unexpected-actor-or-build');
        requireOK(historical ? m.inventory.every(l=>!l.failed && !l.mismatch && !l.conflict &&
            (!l.loss || (loss && l.interrupted && l.source===returningSource))) :
            intactInventory(m.inventory,data,files,created),'unexpected-log-loss');
    }
    requireOK(!data.truncated && !data.incomplete && data.observer && data.segments.every(s=>
        s.build===m.configuration.image && m.inventory.some(l=>l.source===s.source && l.epoch===s.epoch) &&
        (declined || (scenario==='F' && s.source==='B' && !s.processLost) ||
         s.samples.some(x=>x.states?.includes('live')))),'incomplete-observations');
    if (loss) {
        const launches=data.segments.filter(s=>s.source===returningSource).sort((a,b)=>a.start-b.start);
        requireOK(launches[0]?.processLost<launches[1]?.start &&
            (!rejoin || launches[1].samples.some(x=>x.states?.includes('join'))),'missing-relaunch');
        if (expanded || !historical) {
            const other=data.segments.find(s=>s.source!==returningSource);
            requireOK(other?.samples.some(x=>x.request>=launches[0].processLost &&
                x.until<Math.min(launches[1].start,end.wall) && x.states?.includes('paused')),'missing-pause');
        }
    }
    requireOK((declined || created.call===grant.call) && end.call===created.call &&
        end.termination===(declined?'declined':'hungUp') &&
        ['A','B'].every(source=>data.segments.filter(s=>s.source===source).length===
            (loss && source===returningSource?2:1)) &&
        m.coverage===(variant==='standard'?'external':loss?'partial':'complete') &&
        files.length===(variant==='standard'?1:loss?4:3),'unexpected-scenario');
    const values=label=>{
        const row=metrics.find(x=>x.label.endsWith(label));
        if (!row) return;
        const xs=[row.a,row.b].map(parseFloat);
        if (xs.every(Number.isFinite)) return xs;
    };
    const max=label=>{
        const xs=values(label);
        if (xs) return Math.max(...xs);
    };
    const cpu=values('CPU · first 7 s after grant');
    const security=acceptance({files,data,created,grant,end,live:m.live,scenario,historical});
    const requireAcceptance=!historical || expanded || data.liveHeading || process.env.SC_REQUIRE_ACCEPTANCE==='1';
    // Old performance-only revisions remain readable. Preserve their original
    // structural checks even though they cannot provide a Group D verdict.
    if (!requireAcceptance) {
        requireOK(m.live===false && one('cutoff').running===false,'unexpected-scenario');
        if (variant==='instrumented') {
            requireOK(['A','B'].every(source=>files.some(f=>f[0]?.source===source &&
                f.some(e=>e.kind==='stopped' && e.reason==='confirmed') &&
                f.some(e=>e.kind==='firstProgress' && e.reason==='confirmed'))),'missing-audio-confirmation');
        }
    }
    const result={readerVersion,run:id,test:run.number,revision:rev.revision,security,variant,image:m.configuration.image,scenario,
        observedLiveMs:max('grant to observed Live'),cpu7Ms:cpu && Math.round(cpu[0]+cpu[1]),
        peakMiB:max('Sampled peak memory'),observedIdleMs:max('revocation to observed idle'),
        rejoinMs:max('rejoin request to observed Live'),maxGapMs:max('Longest UI sampling gap')};

    if (!historical) {
        requireOK(m.revision===rev.revision,'wrong-revision');
        security.protectedMedia='unverified';
        result.revisionDigest=rev.digest;
        if (loss && variant==='instrumented') result.interruptedTail='unknown';
    }
    verifyAudio({result,variant,rejoin,returningSource,files,data,analysis,grant,end,backend});
    if (requireAcceptance && security.status!=='pass') process.exitCode=1;
    if (timing) timing.push(timingEvidence(result,metrics));
    if (process.env.SC_SHOW_METRICS==='1') result.metrics=metrics;
    return result;
}

function verifyAudio(context) {
    const {result,variant,rejoin,returningSource,files,data,analysis,grant,end,backend}=context;
    const {security}=result;
    // Missing recovery proof must not hide a definite early Live update or
    // discard an independent timing window. Retain v2's original short circuit.
    function check(name,read) {
        let evidence;
        try {
            evidence=read();
        } catch (error) {
            if (!error.safe) throw error;
            evidence={status:'inconclusive',issue:error.safe};
        }
        if (evidence.status==='pass') return;
        if (security.checks[name]!=='fail') {
            security.checks[name]=evidence.status;
            security[name+'Issue']=evidence.issue;
        }
        if (security.status!=='fail') security.status=evidence.status;
        process.exitCode=1;
    }
    if ((rejoin || result.scenario==='F') && variant==='instrumented' &&
        (!historical || expanded || process.env.SC_VERIFY_RECOVERY==='1')) {
        check('recovery',()=>{
            result.recovery=result.scenario==='F' ? verifyEndedAway({files,backend,grant,end,data,historical}) :
                verifyRecovery(files,data,analysis,grant,returningSource);
            return result.recovery;
        });
        if (historical && !result.recovery) return;
    }
    if (!historical || expanded || process.env.SC_VERIFY_RENEWAL==='1') {
        check(historical?'recovery':'renewalOrder',()=>verifyRenewal(context));
    }
}

function verifyRenewal({result,variant,rejoin,returningSource,files,data,analysis,grant,end,backend}) {
    const confirmations=backend.filter(e=>e.kind==='audioRenewed');
    requireOK(confirmations.length===(rejoin?2:0),'unexpected-check-in-count');
    if (!rejoin) return {status:'pass'};
    const token=backend.findLast(e=>e.kind==='tokenIssue' && e.reason==='success');
    requireOK(token && new Set(confirmations.map(e=>e.slot)).size===2 &&
        confirmations.every(e=>[1,2].includes(e.slot) && e.call===grant.call &&
            e.epoch===end.epoch && e.seq>token.seq && e.seq<end.seq),'unconfirmed-recovery');
    const confirmed=confirmations.at(-1);
    if (historical) {
        for (const source of ['A','B']) {
            const observed=data.segments.filter(s=>s.source===source).flatMap(s=>s.samples)
                .find(x=>x.request>=token.wall && x.states?.includes('live'));
            requireOK(observed && observed.until>=confirmed.wall,'premature-live');
            if (variant==='instrumented') {
                const live=files.flat().find(e=>e.source===source && e.kind==='render' &&
                    e.call===grant.call && e.live && e.wall>=token.wall);
                const bound=live && analysis.order.find(x=>x.ref===source+'/'+live.epoch.slice(0,10)+'/'+live.seq)?.aligned;
                requireOK(bound?.server===confirmed.epoch && bound.high>=confirmed.ms,'premature-app-live');
            }
        }
        result.confirmationMs=confirmed.ms-token.ms;
        return {status:'pass'};
    }
    const reopened=data.segments.find(s=>s.source===returningSource && !s.processLost);
    requireOK(token.wall>=reopened.start && tokenSlot(backend,grant,token)===(returningSource==='A'?1:2),
        'wrong-returning-token');
    result.confirmationMs=confirmed.ms-token.ms;
    const status=renewalOrder({confirmed,files,data,analysis,returningSource});
    result.security.checks.renewalOrder=status;
    return {status,issue:status==='fail'?'premature-live':'unproven-live-order'};
}

function report() {
    requireOK(!(historical && args.includes('--v3')),'conflicting-reader-versions');
    const inputs=args.filter(x=>!['--expanded','--historical','--v3'].includes(x));
    const ids=inputs.map(input=>{
        if (hex(input)) return input;
        requireOK(/^\d+$/.test(input),'expected-test-number');
        const matches=readdirSync(root).filter(hex).filter(name=>
            JSON.parse(regular(join(root,name,'run.json'))).number===Number(input));
        requireOK(matches.length===1,'test-not-found');
        return matches[0];
    });
    requireOK(ids.length && new Set(ids).size===ids.length,'choose-distinct-tests');
    const timing=expanded?[]:undefined;
    const trials=ids.map(id=>readTrial(id,timing));
    for (const trial of trials) trial.performance={status:'pass',missing:[],overLimit:[]};
    const groups=Object.groupBy(trials,t=>t.scenario+'-'+t.variant+'-'+t.image);
    const stats={};
    for (const [key,group] of Object.entries(groups)) {
        const row=stats[key]={};
        const {scenario,variant}=group[0];
        const required=['peakMiB','observedIdleMs'];
        if (scenario!=='E') required.push('observedLiveMs','cpu7Ms');
        if (['B','D'].includes(scenario)) {
            required.push('rejoinMs');
            if (expanded) required.push('confirmationMs');
        }
        const limits=expanded ? limitsFor(variant,scenario) : {};
        for (const name of required) {
            const xs=group.map(t=>t[name]).filter(Number.isFinite).sort((a,b)=>a-b);
            const n=xs.length;
            row[name]={n,missing:group.length-n};
            if (n) row[name].median=(xs[Math.floor(n/2)]+xs[Math.floor((n-1)/2)])/2;
            if (n>=20) row[name].p95=xs[Math.ceil(n*.95)-1];
            const override=variant==='standard' ? process.env['SC_MAX_'+name.toUpperCase()] : undefined;
            const limit=override===undefined ? limits[name] : Math.min(limits[name]??Infinity,Number(override));
            if (limit!==undefined) {
                requireOK(Number.isFinite(Number(limit)) && Number(limit)>0,'invalid-limit');
                if (expanded) row[name].limit=Number(limit);
                row[name].overLimit=xs.filter(x=>x>Number(limit)).length;
            }
            for (const trial of group) {
                if (!Number.isFinite(trial[name])) trial.performance.missing.push(name);
                else if (limit!==undefined && trial[name]>Number(limit)) trial.performance.overLimit.push(name);
            }
        }
    }
    for (const {performance:p} of trials) {
        p.status=p.overLimit.length?'fail':p.missing.length?'inconclusive':'pass';
        if (p.status!=='pass') process.exitCode=1;
    }
    console.log(JSON.stringify({trials,stats,timing},null,2));
}

try { report(); }
catch (error) {
    console.error('Trial validation failed:',error.safe??'unreadable evidence');
    process.exitCode=1;
}
