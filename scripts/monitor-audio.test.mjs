import assert from 'node:assert/strict';
import test from 'node:test';
import {mkdtempSync, rmSync, writeFileSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {verifyMonitoring,verifyMonitoringRun,verifyMonitoringSide} from './monitor-audio.mjs';

function shutdown(departedMs, monitorMs=800) {
    return {monitorMs,departedMs,retiredMs:departedMs+10,acknowledgedMs:departedMs+20,
        clearedMs:departedMs+40,ms:departedMs+41};
}

function example() {
    const run = {
        completed:true,ended:true,clean:true,restart:false,scenario:'minute',replacement:false,
        bootToLaunchMs:{},launchToCallMs:1000,
        observer:{initiator:'John',snapshots:8,consistent:true,denied:false,paused:false,removed:false},
        provider:{open:1,issue:2,closed:1,rooms:1,participants:2},
        clients:[1,2].map(slot=>({slot,holds:3,rotations:2,restored:0,tokens:1,grants:10,renewals:5,errors:[]})),
        requests:{directory:20,state:36,call:1,challenge:2,approve:2,approvalRecord:4,token:2,
            presence:6,relayPull:10,relayPush:4,hangup:1}
    };
    const steps = {
        ready:{ms:1,permission:false},accepted:{ms:100,off:true},
        'stage-0':{ms:110,generation:1,capture:false,render:false,received:0,sent:0,inserted:0},
        'stage-10':{ms:500,generation:1,capture:true,render:false,received:4,sent:3,inserted:0},
        monitored:{ms:800,sent:10,received:11,inserted:7},duration:{ms:60800,seconds:60},
        shutdown:shutdown(60810),
        closed:{ms:61000,reason:'hungUp',generation:1,released:true,off:true,checkpoint:'released',outcome:'closed',
            sealed:3010,sent:3010,received:3010,inserted:3006},
        observations:{ms:61001,manual:true,samples:2200,advances:420,stale:15,transitions:4,rotations:2,renewals:5,
            missed:0,restored:0,staleAdvances:2,firstMissMs:0,originalLeaseMs:33700,elapsedMs:60010,proofAgeMs:85,
            maximumGapUs:110000,sent:3010,received:3010,inserted:3006}
    };
    return {run,steps};
}

function check({run,steps}) {
    verifyMonitoringRun(run);
    verifyMonitoringSide(run,'A',steps);
}

test('a final receive surplus after the last monitoring sample fails in either direction',t=>{
    const dir=mkdtempSync(join(tmpdir(),'minute-'));
    t.after(()=>rmSync(dir,{recursive:true,force:true}));
    const {run,steps}=example();
    const store=(name,data)=>writeFileSync(join(dir,name+'.json'),JSON.stringify(data));
    store('outcome',run);
    for (const side of ['A','B']) {
        writeFileSync(join(dir,side+'.log'),"testInitialAudioOnInstalledSimulator]' passed\n** TEST EXECUTE SUCCEEDED **\n");
        for (const [key,value] of Object.entries(steps)) store(side+'-'+key,value);
    }
    assert.equal(verifyMonitoring(dir),'minute');
    for (const side of ['A','B']) {
        store(side+'-closed',{...steps.closed,received:steps.closed.received+1});
        assert.throws(()=>verifyMonitoring(dir),/receive surplus/);
        store(side+'-closed',steps.closed);
    }
    assert.equal(verifyMonitoring(dir),'minute');
});

test('local stop and service confirmation can complete in either order under the same deadline',()=>{
    const data=example();
    check(data);
    data.steps.shutdown.retiredMs=60851;
    check(data);
    data.steps.shutdown=shutdown(60811);
    check(data);
    for (const change of [
        s=>delete s.shutdown,s=>delete s.shutdown.retiredMs,s=>delete s.shutdown.acknowledgedMs,
        s=>delete s.shutdown.clearedMs,s=>s.shutdown.monitorMs++,
        s=>s.shutdown.departedMs=s.duration.ms-1,s=>s.shutdown.departedMs+=2,
        s=>s.shutdown.retiredMs=s.shutdown.departedMs-1,s=>s.shutdown.retiredMs=s.shutdown.ms+1,
        s=>s.shutdown.acknowledgedMs=s.shutdown.departedMs-1,
        s=>s.shutdown.clearedMs=s.shutdown.acknowledgedMs-1,
        s=>s.shutdown.clearedMs=s.shutdown.ms+1,s=>s.shutdown.ms=s.closed.ms+1,
        s=>s.shutdown.retiredMs=0.5,
        ...['retiredMs','clearedMs'].map(key=>s=>{
            s.shutdown[key]=s.shutdown.ms=s.closed.ms=s.observations.ms=s.shutdown.departedMs+10001;
        })
    ]) {
        const bad=example();
        change(bad.steps);
        assert.throws(()=>check(bad));
    }
});

test('duration uses observed progress even when writing the first record is delayed',()=>{
    const data=example();
    data.steps.monitored.ms+=250;
    check(data);
    data.steps.duration.ms--;
    assert.throws(()=>check(data));
    data.steps.duration.ms++;
    data.steps.monitored.ms=data.steps.duration.ms+1;
    assert.throws(()=>check(data));
});

test('historical combined stops need explicit offline selection and cannot mask a bad new receipt',()=>{
    const {run,steps}=example();
    steps.shutdown.retiredMs=0;
    assert.throws(()=>verifyMonitoringSide(run,'A',steps,{legacy:true}));
    delete steps.shutdown;
    assert.throws(()=>verifyMonitoringSide(run,'A',steps));
    verifyMonitoringSide(run,'A',steps,{legacy:true});
    steps.closed.off=false;
    assert.throws(()=>verifyMonitoringSide(run,'A',steps,{legacy:true}));
});

test('a call must keep the same two sessions across presence rotations and lease boundaries',()=>{
    check(example());
    for (const change of [
        r=>r.clients[0].tokens++,r=>r.clients[1].slot=1,r=>r.clients[0].rotations--,
        r=>r.clients[0].renewals--,r=>r.clients[0].grants=5,r=>r.provider.issue++,
        r=>r.observer.consistent=false,r=>r.observer.snapshots=1,r=>r.provider.closed=0,
        r=>r.completed=false,r=>r.clean=false,r=>r.ended=false,r=>r.requests.hangup=3,
        r=>r.requests.presence--,r=>r.requests.call++,r=>r.requests.token++
    ]) {
        const data=example();
        change(data.run);
        assert.throws(()=>check(data));
    }
});

test('a fresh sender, decoder, duration, permission state and confirmed retirement are all required',()=>{
    for (const change of [
        s=>s.ready.permission=true,s=>s.accepted.off=false,s=>s['stage-0'].render=true,
        s=>s['stage-0'].inserted=1,s=>s['stage-10'].generation=2,s=>s.duration.ms--,
        s=>s.observations.maximumGapUs=2000000,s=>s.observations.rotations=0,
        s=>s.observations.advances=1,s=>s.observations.renewals=0,s=>s.observations.manual=false,
        s=>s.closed.generation=2,s=>s.closed.off=false,s=>s.closed.sent--,s=>s.closed.released=false,
        ...['sent','received','inserted'].map(key=>s=>s.observations[key]=s.monitored[key])
    ]) {
        const data=example();
        change(data.steps);
        assert.throws(()=>check(data));
    }
});

test('the outage run needs every injected status, both hints, a drop, a late reply and actual recovery',()=>{
    const data=example();
    const {run,steps}=data;
    run.scenario='faults';
    run.requests.state=120;
    run.requests.presence=26;
    run.observer.snapshots=38;
    const statuses=[429,500,502,503,504];
    for (const c of run.clients) {
        c.errors=[...statuses.map(status=>({status})),...statuses.map(status=>({status,retry:1})),
            {status:'drop'},{status:'delay'}];
        Object.assign(c,{restored:12,grants:55,renewals:40,holds:13,rotations:12});
    }
    Object.assign(steps.observations,{rotations:12,renewals:28,transitions:33,stale:350,ms:301001,
        missed:12,restored:12,firstMissMs:10015,elapsedMs:300010});
    steps.duration={ms:300800,seconds:300};
    steps.shutdown=shutdown(300810);
    steps.closed.ms=301000;
    check(data);
    for (const change of [
        r=>r.run.clients[0].errors.pop(),r=>r.run.clients[1].errors[8].retry=0,
        r=>r.run.clients[1].restored--,r=>r.steps.observations.transitions=1,
        r=>r.steps.observations.stale=0,r=>r.steps.observations.renewals++,
        r=>r.steps.observations.staleAdvances=0,r=>r.steps.observations.restored--,
        r=>Object.assign(r.steps.observations,{missed:0,restored:0,firstMissMs:0})
    ]) {
        const bad=structuredClone(data);
        change(bad);
        assert.throws(()=>check(bad));
    }
});

test('a missing renewal must run on fresh protected audio up to the original limit',()=>{
    const data=example(), {run,steps}=data;
    run.scenario='expiry';
    for (const c of run.clients) Object.assign(c,{errors:[{status:503,retry:60}],renewals:1});
    delete steps.duration;
    steps.closed.ms=35000;
    steps.shutdown=shutdown(34500);
    const last=steps.observations;
    Object.assign(last,{elapsedMs:33700,ms:35002,missed:1,restored:0,staleAdvances:12,
        firstMissMs:10050,renewals:0});
    check(data);
    for (const change of [{elapsedMs:11000},{proofAgeMs:1900},{staleAdvances:0},{restored:1},
        {originalLeaseMs:29000},{firstMissMs:0},{renewals:1}]) {
        const bad=structuredClone(data);
        Object.assign(bad.steps.observations,change);
        assert.throws(()=>check(bad));
    }
});

test('a paused server needs a two-second proof gap before local retirement',()=>{
    const data=example(), {run,steps}=data;
    run.scenario='stall';
    run.observer.paused=true;
    for (const c of run.clients) Object.assign(c,{holds:1,rotations:0,renewals:0});
    run.requests.presence=2;
    delete steps.duration;
    steps.closed.ms=3550;
    steps.shutdown=shutdown(3000);
    Object.assign(steps.observations,{elapsedMs:2200,proofAgeMs:2010,ms:3551,rotations:0,renewals:0});
    check(data);
    for (const age of [100,1599,3000]) {
        steps.observations.proofAgeMs=age;
        assert.throws(()=>check(data));
    }
});

test('a late first record cannot extend a fault shutdown deadline',()=>{
    for (const [scenario,limit] of [['stall',8000],['expiry',40000],['denial',16000],['replaced',16000]]) {
        const data=example(), {run,steps}=data;
        run.scenario=scenario;
        run.observer.paused=scenario==='stall';
        run.observer.denied=scenario==='denial';
        run.replacement=scenario==='replaced';
        if (run.replacement) run.provider.issue=3;
        const rotations=scenario==='expiry'?1:0;
        run.requests.presence=2*(rotations+1);
        for (const c of run.clients) {
            Object.assign(c,{holds:rotations+1,rotations});
            if (scenario==='expiry') c.errors=[{status:503,retry:60}];
            if (scenario==='denial' && c.slot===1) c.errors=[{status:403}];
            c.renewals=c.errors.length;
        }
        delete steps.duration;
        const elapsedMs=scenario==='stall'?2200:scenario==='expiry'?33700:10000;
        steps.monitored.ms+=250;
        steps.shutdown=shutdown(800+elapsedMs);
        steps.closed.ms=800+limit-1;
        Object.assign(steps.observations,{elapsedMs,ms:800+limit+1,renewals:0,rotations});
        if (scenario==='stall') steps.observations.proofAgeMs=2010;
        if (scenario==='expiry') Object.assign(steps.observations,{missed:1,firstMissMs:10050,staleAdvances:12});
        check(data);
        steps.closed.ms++;
        assert.throws(()=>check(data),scenario);
        steps.closed.ms++;
        assert.throws(()=>check(data),scenario);
    }
});

test('the controlled refusal must stop both phones before release and without a packet',()=>{
    const {run,steps}=example();
    run.scenario='refusal';
    run.observer.removed=true;
    for (const c of run.clients) Object.assign(c,{grants:1,renewals:0,holds:1,rotations:0});
    run.requests.presence=2;
    delete steps.monitored;
    delete steps.duration;
    delete steps['stage-10'];
    steps['stage-2']={...steps['stage-0'],ms:4800};
    steps.shutdown=shutdown(4810,0);
    Object.assign(steps.closed,{reason:'canceled',released:false,checkpoint:'peerTrack',outcome:'room',
        sealed:0,sent:0,received:0,inserted:0});
    for (const k of Object.keys(steps.observations)) {
        if (!['manual','ms'].includes(k)) steps.observations[k]=0;
    }
    check({run,steps});
    assert.throws(()=>verifyMonitoringSide(run,'B',steps));
    steps['stage-3']=steps['stage-2'];
    verifyMonitoringSide(run,'B',steps);
    steps.closed.sealed=1;
    assert.throws(()=>check({run,steps}));
});

test('only fixed fields may cross the evidence boundary',()=>{
    for (const name of Object.keys(example().steps)) {
        const data=example();
        data.steps[name].credential='test';
        assert.throws(()=>check(data));
    }
    for (const name of ['provider','requests','observer','clients']) {
        const data=example();
        const member=name==='clients'?data.run.clients[1]:data.run[name];
        member.sessionID='test';
        assert.throws(()=>check(data));
    }
});
