// Independent, keyless evidence for the opt-in two-simulator manual-engine runs.
// Room names, tokens, identities and provider SIDs never leave this process.
import assert from 'node:assert/strict';
import {existsSync, readFileSync, writeFileSync} from 'node:fs';
import {createRequire} from 'node:module';
import {join} from 'node:path';
import {setTimeout as delay} from 'node:timers/promises';
import {pathToFileURL} from 'node:url';
import {onlyFields,requireCount,verifyRetirement,verifyHosted} from './verify-initial-audio.mjs';

export const secondsFor = Object.freeze({short:5,minute:60,faults:300,soak:600,denial:0,replaced:0,stall:0,expiry:0,refusal:0});
const errors = [429,500,502,503,504];
const faults = [...errors.map(status=>({status})),...errors.map(status=>({status,retry:1})),
    {status:'drop'},{status:'delay'}];

export function observeCall({scenario,dir,host,apiKey,apiSecret,initiator}) {
    const load = createRequire(new URL('../Backend/package.json',import.meta.url));
    const {RoomServiceClient,TrackSource,ParticipantInfo_State} = load('livekit-server-sdk');
    const {Encryption_Type} = load('@livekit/protocol');
    const provider = new RoomServiceClient('http://127.0.0.1:17880',apiKey,apiSecret,{requestTimeout:3});
    const continuous = new Map(), presence = new Map(), active = new Map();
    const summary = {snapshots:0,consistent:true,paused:false,denied:false,removed:false};
    let timer, poll, next = 0, target, participants;
    const caller = initiator==='John'?'A':'B', other = caller==='A'?'B':'A';
    function both(step) { return ['A','B'].every(side=>existsSync(join(dir,side+'-'+step+'.json'))); }
    function closing() { return ['A','B'].some(side=>existsSync(join(dir,side+'-closed.json'))); }
    function ready() {
        if (scenario!=='refusal') return both('monitored');
        return !summary.removed && existsSync(join(dir,caller+'-stage-2.json')) &&
            existsSync(join(dir,other+'-stage-3.json'));
    }
    async function inspect(rooms,identities) {
        const participants = await provider.listParticipants('securecom-'+[...rooms][0]);
        assert(participants.length===2 && identities.size===2 && rooms.size===1);
        const seen = new Set();
        for (const p of participants) {
            const [track] = p.tracks;
            assert(identities.has(p.identity) && !seen.has(p.identity) && p.sid && p.state===ParticipantInfo_State.ACTIVE);
            seen.add(p.identity);
            assert(p.tracks.length===1 && track.sid && !track.muted && track.source===TrackSource.MICROPHONE &&
                track.encryption===Encryption_Type.CUSTOM && track.mimeType==='audio/opus');
            const value = p.sid+' '+track.sid;
            if (!continuous.has(p.identity)) continuous.set(p.identity,value);
            assert(continuous.get(p.identity)===value);
        }
        summary.snapshots++;
        if (scenario==='refusal') {
            assert(target && identities.has(target));
            await provider.removeParticipant('securecom-'+[...rooms][0],target);
            summary.removed=true;
            writeFileSync(join(dir,'removed.json'),JSON.stringify({caller}),{flag:'wx'});
        }
        if (scenario==='stall' && !summary.paused) {
            // Only this runner's pinned local child. Do not freeze either
            // app or the approval service that acknowledges termination.
            assert(host.kill('SIGSTOP'));
            try {
                summary.paused = true;
                await delay(2550);
            } finally { assert(host.kill('SIGCONT')); }
        }
    }
    return {
        start(rooms,identities) {
            timer = setInterval(()=>{
                if (poll || !ready() || closing() || performance.now()<next) return;
                next = performance.now()+8000;
                poll = inspect(rooms,identities).catch(()=>{ summary.consistent=false; }).finally(()=>{ poll=null; });
            },100);
        },
        issued(client,identity,session) {
            assert(!presence.has(client) && session && participants?.includes(identity));
            presence.set(client,session);
            Object.assign(client,{slot:participants.indexOf(identity)+1,holds:0,rotations:0,errors:[],restored:0});
        },
        presence(client,req,res) {
            assert(presence.get(client) && presence.get(client)===req.headers['x-sc-presence']);
            client.holds++;
            const start = performance.now();
            res.once('finish',()=>{
                if (res.statusCode===204) {
                    assert(performance.now()-start>=23000);
                    client.rotations++;
                }
            });
        },
        intercept(client,state,res,send) {
            if (state.descriptor) {
                const slot = initiator==='John'?1:2;
                assert.equal(state.descriptor.initiatorSlot,slot);
                const ids = [state.descriptor.participant1,state.descriptor.participant2];
                assert(ids.every((id,i)=>id && (!participants || id===participants[i])));
                participants=ids;
                target=ids[slot-1];
            }
            if (!state.audioSessionCurrent || !state.audioPresenceReady) return false;
            const at = performance.now();
            const pending = active.get(client);
            if (pending) {
                assert(!state.audioLeaseRenewed,'renewal before fresh session confirmation');
                assert(at>=pending.after,'retry before guidance');
                client.restored++;
                active.delete(client);
            }
            if (!state.audioLeaseRenewed) return false;
            let action;
            if (scenario==='denial' && !summary.denied) {
                summary.denied=true;
                action={status:403};
            } else if (scenario==='expiry') {
                action={status:503,retry:60};
            } else if (scenario==='faults' && client.renewals===2*client.errors.length+1) {
                action=faults[client.errors.length];
            }
            if (!action) return false;
            const {status,retry} = action;
            client.errors.push(action);
            active.set(client,{after:at+(retry ?? 0)*1000});
            if (status==='drop') res.destroy();
            else if (status==='delay') setTimeout(()=>{ if (!res.destroyed) send(); },1250);
            else {
                res.statusCode=status;
                if (retry) res.setHeader('Retry-After',String(retry));
                res.setHeader('Connection','close');
                send(false);
            }
            return true;
        },
        async finish() {
            clearInterval(timer);
            await poll;
            return summary;
        },
    };
}

function counts(row,fields) {
    onlyFields(row,fields);
    for (const key of fields.split(' ')) requireCount(row[key]);
}

export function verifyMonitoringRun(run) {
    const {provider,clients,requests,scenario,observer} = run;
    onlyFields(run,'scenario clients provider requests ended clean completed restart replacement bootToLaunchMs launchToCallMs observer');
    assert(Object.hasOwn(secondsFor,scenario));
    assert(run.completed===true && run.ended===true && run.clean===true);
    assert(run.restart===false || (run.restart===true && scenario==='short'));
    requireCount(run.launchToCallMs);
    if (run.restart) counts(run.bootToLaunchMs,'A B');
    else assert.deepEqual(run.bootToLaunchMs,{});
    assert(run.replacement===(scenario==='replaced'));
    counts(provider,'open issue closed rooms participants');
    assert(provider.open>0 && provider.open<=provider.issue);
    assert(provider.rooms===1 && provider.participants===2 && provider.closed===1 && provider.issue===(run.replacement?3:2));
    onlyFields(requests,'state directory changes call approve challenge approvalRecord token presence relayPull relayPush hangup');
    for (const n of Object.values(requests)) requireCount(n,1);
    assert(requests.call===1 && requests.approve===2 && requests.challenge===2 && requests.approvalRecord===4);
    assert(requests.directory>=2 && requests.relayPull>=2 && requests.relayPush>=2);
    assert([1,2].includes(requests.hangup) || (scenario==='expiry' && !requests.hangup));
    assert(requests.token===2 && clients.length===2 && requests.presence===clients.reduce((n,c)=>n+c.holds,0));
    onlyFields(observer,'snapshots consistent paused denied removed initiator');
    requireCount(observer.snapshots);
    assert(['John','Mark'].includes(observer.initiator));
    const seconds = secondsFor[scenario];
    assert(observer.consistent===true && observer.snapshots>=Math.max(1,Math.floor(seconds/10)),'provider continuity');
    assert(observer.paused===(scenario==='stall') && observer.denied===(scenario==='denial'));
    assert(observer.removed===(scenario==='refusal'));
    assert(requests.state>=clients.reduce((n,c)=>n+c.grants,0));
    assert.deepEqual(clients.map(c=>c.slot).sort(),[1,2]);
    for (const client of clients) {
        const {errors:injected,...metrics} = client;
        counts(metrics,'tokens slot grants renewals holds rotations restored');
        assert(client.tokens===1 && client.holds===client.rotations+1);
        assert(client.rotations>=Math.floor(Math.max(0,seconds-1)/24));
        assert(client.grants>=client.renewals+(scenario==='refusal'?1:3));
        if (scenario==='refusal') assert(client.grants===1);
        assert(client.renewals>=Math.floor(seconds/15));
        if (scenario==='faults') {
            assert.deepEqual(client.errors,faults);
            assert.equal(client.restored,faults.length);
            assert(client.renewals>=2*faults.length);
        } else if (scenario==='expiry') {
            assert.deepEqual(client.errors,[{status:503,retry:60}]);
            assert.equal(client.restored,0);
        } else if (scenario!=='denial') assert.deepEqual(injected,[]);
    }
    if (scenario==='denial') assert.deepEqual(clients.flatMap(c=>c.errors),[{status:403}]);
}

function checkShutdown(steps,previous) {
    const {shutdown,closed,observations,monitored,duration,accepted} = steps;
    counts(shutdown,'ms monitorMs departedMs retiredMs acknowledgedMs clearedMs');
    const {ms,monitorMs,departedMs,retiredMs,acknowledgedMs,clearedMs} = shutdown;
    assert(previous<=departedMs && departedMs<=retiredMs && retiredMs<=ms);
    assert(departedMs<=acknowledgedMs && acknowledgedMs<=clearedMs && clearedMs<=ms);
    assert(Math.max(retiredMs,clearedMs)-departedMs<=10000 && ms<=closed.ms);
    if (duration) assert(duration.ms<=departedMs);
    if (monitored) {
        assert(accepted.ms<=monitorMs && monitorMs<=monitored.ms && monitored.ms<=departedMs);
        // Each timestamp and the interval are truncated to integer milliseconds.
        const delta = departedMs-monitorMs-observations.elapsedMs;
        assert(delta===0 || delta===1);
    } else assert.equal(monitorMs,0);
}

export function verifyMonitoringSide(run,side,steps,{legacy=false}={}) {
    const {scenario,observer} = run;
    const seconds = secondsFor[scenario];
    const {ready,accepted,monitored:first,observations:last,closed,duration:done} = steps;
    const client = run.clients.find(c=>c.slot===(side==='A'?1:2));
    const fields = Object.keys(steps);
    assert(fields.every(key=>/^(ready|accepted|monitored|observations|closed|duration|shutdown|stage-([0-9]|10))$/.test(key)));
    for (const step of Object.values(steps)) requireCount(step.ms);
    onlyFields(ready,'ms permission');
    onlyFields(accepted,'ms off');
    assert(ready.permission===false && accepted.off===true && last.manual===true && ready.ms<=accepted.ms);
    const {manual,...observations} = last;
    counts(observations,'samples advances transitions stale rotations renewals missed restored staleAdvances '+
        'firstMissMs originalLeaseMs elapsedMs proofAgeMs maximumGapUs sent received inserted ms');
    assert(last.restored<=last.missed && last.staleAdvances<=Math.min(last.stale,last.advances));
    assert(last.firstMissMs<=last.elapsedMs && Boolean(last.firstMissMs)===Boolean(last.missed));
    assert(last.ms>=closed.ms && closed.ms>=accepted.ms && last.samples>=last.advances && last.stale<=last.samples);
    assert(last.renewals + client.errors.length <= client.renewals && last.rotations <= client.rotations);
    let previous=accepted.ms;
    for (const phase of fields.filter(k=>k.startsWith('stage-')).sort((a,b)=>a.slice(6)-b.slice(6))) {
        const {capture,render,...stage}=steps[phase];
        counts(stage,'ms generation sent received inserted');
        assert(stage.generation===1 && stage.ms>=previous && stage.ms<=closed.ms);
        assert(capture===(phase==='stage-10') && typeof render==='boolean');
        if (!capture) assert(!render && stage.inserted===0);
        previous=stage.ms;
    }
    // Historical offline replay is explicit. A live run cannot omit a
    // receipt or select the older format through the data it supplies.
    if (legacy) assert(!Object.hasOwn(steps,'shutdown'));
    else checkShutdown(steps,previous);
    assert(Boolean(done)===Boolean(seconds));
    if (scenario==='refusal') {
        const caller = (observer.initiator==='John')===(side==='A');
        assert(!first && !steps['stage-10'] && last.samples===0 && last.renewals===0);
        assert(!last.elapsedMs && !last.originalLeaseMs && !last.proofAgeMs && !last.missed);
        assert(steps['stage-0'] && steps[caller?'stage-2':'stage-3']);
        if (caller) assert(steps['stage-2'].ms-steps['stage-0'].ms>=4600);
        assert(closed.reason==='canceled' && closed.sealed===0 && closed.received===0);
        verifyRetirement(closed,1,false,last);
        return;
    }
    counts(first,'ms sent received inserted');
    assert(steps['stage-10'].ms<=first.ms && first.ms<=closed.ms);
    assert(first.sent>0 && first.received>=first.inserted && first.inserted>0);
    assert(last.originalLeaseMs>0 && last.originalLeaseMs<=35000);
    // The timer starts when the loop observes progress. File creation can be
    // scheduled later, especially on the first call after simulator boot.
    const origin = legacy ? first.ms : steps.shutdown.monitorMs;
    assert(last.elapsedMs<=closed.ms-origin+2 && last.elapsedMs>=seconds*1000);
    assert(last.samples>=seconds*5 && last.advances>=Math.max(1,seconds) && last.maximumGapUs<2_000_000);
    assert(last.rotations>=Math.floor(Math.max(0,seconds-1)/24));
    if (seconds) {
        counts(done,'seconds ms');
        assert(done.seconds===seconds && done.ms>=first.ms && done.ms>=origin+seconds*1000 && done.ms<=closed.ms);
        assert(closed.reason==='hungUp' && last.renewals>=Math.floor(seconds/15));
        assert(last.maximumGapUs>0);
        for (const key of ['sent','received','inserted']) assert(last[key]>first[key]);
    } else {
        assert(['canceled','hungUp','reconnectExpired'].includes(closed.reason));
        assert(closed.ms-origin < (scenario==='expiry'?40000:scenario==='stall'?8000:16000));
    }
    if (scenario==='faults') {
        assert(last.transitions>=faults.length*2 && last.staleAdvances>0);
        assert(last.missed>=faults.length && last.restored>=faults.length);
    }
    if (scenario==='expiry') {
        assert(last.staleAdvances>=10 && last.renewals===0 && last.missed===1 && last.restored===0);
        assert(last.firstMissMs>=8000 && last.originalLeaseMs>=21000);
        assert(last.elapsedMs>=last.originalLeaseMs-750 && last.elapsedMs<=last.originalLeaseMs+1000);
        assert(last.proofAgeMs<1500);
    }
    if (scenario==='stall') assert(last.proofAgeMs>=1600 && last.proofAgeMs<3000 && !last.renewals);
    if (scenario==='denial' || scenario==='replaced') assert(last.elapsedMs>=8000);
    verifyRetirement(closed,1,true,last);
}

export function verifyMonitoring(dir,options) {
    const read = name=>JSON.parse(readFileSync(join(dir,name),'utf8'));
    const run=read('outcome.json');
    verifyMonitoringRun(run);
    if (run.scenario==='refusal') {
        assert.deepEqual(read('removed.json'),{caller:run.observer.initiator==='John'?'A':'B'});
    }
    const samples=[];
    const result=verifyHosted(dir,run,(side,steps)=>{
        verifyMonitoringSide(run,side,steps,options);
        samples.push(steps);
    });
    for (const [i,self] of samples.entries()) {
        const peer=samples[1-i];
        if (self.monitored) {
            assert(self.observations.received<=peer.closed.sent && self.observations.sent>=self.monitored.sent);
        }
    }
    return result;
}

if (process.argv[1] && import.meta.url===pathToFileURL(process.argv[1]).href) {
    const legacy = process.argv[2]==='--legacy-combined-stop';
    const dirs = process.argv.slice(legacy ? 3 : 2);
    assert(dirs.length);
    for (const dir of dirs) console.log(legacy?'Verified historical combined stop':'Verified',verifyMonitoring(dir,{legacy}));
}
