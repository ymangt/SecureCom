import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, realpathSync, rmSync, writeFileSync, readFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { spawnSync } from 'node:child_process';
import { acceptance, pausedCounter } from './release-acceptance.mjs';
import { scenarioFor, timingEvidence, verifyEndedAway } from './campaign-evidence.mjs';
import { limitsFor } from './campaign-limits.mjs';
import { Controller } from '../DiagnosticsCollector/controller.mjs';
import { Monitor, providerSnapshot } from '../DiagnosticsCollector/performance.mjs';
import { digest } from '../DiagnosticsCollector/private.mjs';
import { merge } from './diagnostics.mjs';
import { publish } from './report.mjs';

// Wall times are truncated milliseconds. SDK sample times are microseconds.
const paused={wall:10000,ms:100}, restarting={wall:12400,ms:2500};
const tx=(sample,logged,packets=915,extra={})=>({
    wall:paused.wall+logged,ms:paused.ms+logged,sampleUs:paused.wall*1000+sample,
    track:1,streams:1,packets,...extra
});
const check=(...samples)=>pausedCounter(paused,restarting,samples);
const first=tx(906316,1114), second=tx(1908500,2128);

test('pause counts distinct SDK samples only and separates a delayed pre-pause baseline',()=>{
    const stale=tx(-96749,906);
    const result=check(stale,first,second);
    assert.equal(result.status,'pass');
    assert.equal(result.flatSamples,2);
    assert.equal(result.prePauseSamples,1);
    assert.equal(check(first,second).status,'pass');
    assert.equal(check(stale,first).status,'inconclusive');
    assert.equal(check(first,tx(906316,1900)).status,'inconclusive');
});

test('a counter change straddling the pause stays unresolved, interior growth fails',()=>{
    // Sanitized first three observations of the interrupted proof in test 39.
    const edge=check(tx(-96749,906,912),first,second);
    assert.equal(edge.status,'inconclusive');
    assert.equal(edge.issue,'pause-boundary-ambiguous');
    assert.equal(edge.flatSamples,2);
    assert.equal(check(first,tx(1908500,2128,916)).status,'fail');
    assert.equal(check(first,tx(1908500,2128,914)).status,'inconclusive');
});

test('pause rejects unknown clocks, stream changes, stale data and sparse coverage',()=>{
    for (const override of [{track:2},{track:null},{streams:2},{packets:null},{sampleUs:null},
        {sampleUs:NaN},{sampleUs:0},{sampleUs:first.sampleUs-1},{sampleUs:restarting.wall*1000},
        {wall:paused.wall+1500},{ms:200}]) {
        assert.equal(check(first,{...second,...override}).status,'inconclusive');
    }
    assert.equal(check(tx(500,1),first).status,'inconclusive');
    assert.equal(check(tx(1000000,800),second).status,'inconclusive');
    const late={wall:16000,ms:6100};
    assert.equal(pausedCounter(paused,late,[first,second]).status,'inconclusive');
    assert.equal(pausedCounter(paused,late,[first,tx(5100000,5200)]).status,'inconclusive');
});

const run='1'.repeat(32), epoch='2'.repeat(32), call='3'.repeat(24), image='4'.repeat(64);
function fixture(variant='instrumented', retry=false) {
    const backend=[];
    const event=(kind,fields={},wall=1000+backend.length)=>{
        const row={v:1,run,epoch,source:'N',kind,wall,ms:wall-1000,seq:backend.length+1,...fields};
        backend.push(row);
        return row;
    };
    event('begin',{mode:'node',os:'26.15.1',build:image});
    event('profile',{reason:'loopback'});
    const created=event('created',{call,slot:1});
    let grant;
    for (const slot of [1,2]) {
        const op={op:backend.length+1,route:'approve'};
        event('receipt',{...op,link:'missing'});
        event('auth',{...op,slot});
        event('decision',{...op,call,required:'verified'});
        grant=event('approved',{...op,call,granted:slot===2});
    }
    event('auth',{route:'hangup',op:90,slot:2},9999);
    const end=event('revoked',{route:'hangup',op:90,call,termination:'hungUp'},10000);
    const attempt=(number,reason)=>{
        const fields={call,attempt:number};
        const at=10000+number*1000;
        event('cleanupStart',fields,at);
        event('cleanupProvider',fields,at);
        event('delete',{...fields,reason:'started'},at);
        event('delete',{...fields,reason},at);
        event('cleanupResult',{...fields,reason,closure:reason==='failed',removal:false,count:0,
            retryMs:reason==='failed'?1000:0},at);
    };
    attempt(1,retry?'failed':'confirmed');
    if (retry) attempt(2,'absent');
    event('cutoff',{running:false,granted:false,count:0},16001);
    event('end',{drops:0},16002);
    const data={run,variant,observer:true,liveHeading:true,measurementEnd:15000,stop:16000,
        release:{enrollment:'pass',provider:{epoch,start:15001,at:15500,rooms:0,participants:0,microphones:0}},
        segments:['A','B'].map(source=>({source,epoch:source.toLowerCase().repeat(32),build:image,start:500,
            samples:Array.from({length:14},(_,i)=>({at:500+1000*i,cpuMs:10*i,rssKiB:1024,
                request:500+1000*i,until:510+1000*i,states:[i===0 || i>=10?'ready':'live']}))}))};
    const files=[backend];
    if (variant==='instrumented') for (const {source,epoch} of data.segments) {
        files.push([{kind:'firstProgress',call,reason:'confirmed'},{kind:'disconnect',call,reason:'started'},
            {kind:'engine',reason:'confirmed',running:false,mic:false,input:false},
            {kind:'stopped',call,reason:'confirmed'},{kind:'end',drops:0}].map((e,i)=>({...e,source,epoch,op:7,seq:i+1})));
    }
    return {created,grant,end,files,data,live:false};
}

function decline() {
    const trial=fixture();
    const {files,data,end}=trial;
    trial.scenario='E';
    delete trial.grant;
    end.termination='declined';
    files[0]=files[0].filter(e=>e.seq<=7 || e.route==='hangup' || ['cutoff','end'].includes(e.kind));
    const req='5'.repeat(24);
    for (const e of files[0].filter(e=>e.route==='approve')) Object.assign(e,{link:'linked',label:'A',req});
    for (const [i,segment] of data.segments.entries()) {
        const {source,epoch}=segment;
        for (const sample of segment.samples) sample.states=sample.request<end.wall?['active']:['ready'];
        const signed=[{kind:'intent',reason:'approve',call,op:7},{kind:'challenge',call,op:7},
            {kind:'signature',reason:'required',op:7,granted:true},
            {kind:'send',route:'approve',req,call,op:7}];
        files[i+1]=[{kind:'begin'},...(source==='A'?signed:[]),
            {kind:'applied',call,ended:true,termination:'declined',fresh:true,granted:false},
            {kind:'end',drops:0}].map((e,j)=>({...e,v:1,run,source,epoch,seq:j+1}));
    }
    return trial;
}

test('decline evidence cannot link a send from another capture or schema',()=>{
    for (const change of [{run:'0'.repeat(32)},{v:2},{run:undefined}]) {
        const trial=decline();
        Object.assign(trial.files[1].find(e=>e.kind==='send'),change);
        assert.equal(acceptance(trial).status,'inconclusive');
    }
});

test('decline permits successful signing but blocks grants, tokens, input and missing end evidence',()=>{
    assert.equal(acceptance(decline()).status,'pass');
    for (const change of [
        t=>t.files[0].splice(-2,0,{source:'N',kind:'tokenIssue',epoch}),
        t=>t.files[0].find(e=>e.kind==='approved').granted=true,
        t=>t.files[1].at(-2).granted=true,
        t=>t.files[2].at(-2).mic=true,
        t=>t.files[2].at(-2).fresh=false,
        t=>t.files[1].splice(1,0,{kind:'input',reason:'started'}),
        t=>t.data.segments[0].samples[1].states=['join']
    ]) {
        const trial=decline();
        change(trial);
        assert.notEqual(acceptance(trial).status,'pass');
    }
});

test('E binds the sole signer to the submitted caller operation and rejects even unsubmitted peer work',()=>{
    for (const event of [{kind:'tap',reason:'approve'}, {kind:'intent',reason:'approve'},
        {kind:'face',reason:'simulator'}, {kind:'challenge'}, {kind:'key',reason:'required'},
        {kind:'signature',reason:'required',granted:true}, {kind:'signatureBytes',reason:'required'},
        {kind:'send',route:'challenge'}, {kind:'send',route:'approve'}]) {
        const t=decline();
        t.files[2].splice(1,0,{source:'B',epoch:t.data.segments[1].epoch,op:8,...event});
        assert.equal(acceptance(t).status,'fail',JSON.stringify(event));
    }
    for (const route of ['challenge','approve']) {
        const t=decline();
        t.files[0].splice(-4,0,{source:'N',epoch,kind:'auth',route,op:55,slot:2});
        assert.equal(acceptance(t).status,'fail');
    }
    for (const patch of [{op:8},{call:'other'},{epoch:'other'},{source:'B'},{granted:false}]) {
        const t=decline();
        Object.assign(t.files[1].find(e=>e.kind==='signature'),patch);
        assert.notEqual(acceptance(t).status,'pass');
    }
    const t=decline();
    t.files[1].find(e=>e.kind==='send').req='6'.repeat(24);
    assert.notEqual(acceptance(t).status,'pass');
});

test('expanded paths follow the actual caller, loss, end and relaunch order',()=>{
    const trial=fixture();
    const {created,end,data}=trial;
    const path=()=>scenarioFor(created,end,data);
    assert.equal(path(),'A');
    end.termination='declined';
    assert.equal(path(),'E');
    end.termination='hungUp';
    created.slot=2;
    assert.equal(path(),'C');
    data.segments[1].processLost=5000;
    data.segments.push({source:'B',start:9000});
    assert.equal(path(),'B');
    data.segments[2].start=11000;
    assert.equal(path(),'F');
    created.slot=1;
    assert.throws(path);
    data.segments[1].source=data.segments[2].source='A';
    data.segments[2].start=9000;
    assert.equal(path(),'D');
});

test('hangup during absence requires flat outgoing samples until hangup and no return to audio',()=>{
    const survivor=[
        {source:'A',...paused,kind:'peerPause',reason:'confirmed',call,mic:false,seq:1},
        {...first,kind:'outgoing',seq:2},{...second,kind:'outgoing',seq:3},
        {...restarting,kind:'tap',call,reason:'end',seq:4}
    ];
    const backend=[1,2].flatMap(slot=>tokenEvents(slot,slot*4,3000));
    const progress={kind:'firstProgress',call,reason:'confirmed',wall:4000};
    survivor.unshift({...progress,source:'A'});
    const files=[survivor,[{...progress,source:'B'}]];
    const data={segments:[{source:'B',processLost:9000},{source:'B',start:14000,epoch:'new'}]};
    const check=()=>verifyEndedAway({files,backend,grant:{wall:2000,call,epoch,seq:1},end:{wall:13000},data});
    assert.equal(check().status,'pass');
    for (const patch of [{op:4},{epoch:'wrong'},{route:'approve'},{seq:99}]) {
        const auth=backend.find(e=>e.slot===2);
        const original={...auth};
        Object.assign(auth,patch);
        assert.throws(check);
        Object.assign(auth,original);
    }
    survivor[3].packets++;
    assert.equal(check().status,'fail');
    survivor[3].packets--;
    survivor.push({seq:5,kind:'peerResume'});
    assert.deepEqual(check(),{status:'fail',issue:'audio-after-pause'});
    survivor.pop();
    backend.push({kind:'tokenIssue',wall:14500});
    assert.deepEqual(check(),{status:'fail',issue:'token-after-loss'});
    backend.pop();
    files[1][0].wall=14010;
    assert.throws(check);
});

function tokenEvents(slot,op,wall) {
    const common={epoch,route:'token',op,wall,source:'N'};
    return [{...common,seq:op,kind:'receipt',link:'missing'},
        {...common,seq:op+1,kind:'auth',slot},
        {...common,seq:op+2,kind:'tokenIssue',reason:'started',call},
        {...common,seq:op+3,kind:'tokenIssue',reason:'success',call,ended:false}];
}

test('a cold launch after hangup must apply the end without a new grant, Join or input',()=>{
    const trial=fixture();
    const {files,data}=trial;
    trial.scenario='F';
    data.segments[1].processLost=9500;
    const relaunch={source:'B',epoch:'reopened',start:10500,
        samples:[{request:11000,until:11100,states:['ended','ready']}]};
    data.segments.push(relaunch);
    const ended={kind:'applied',call,fresh:true,ended:true,termination:'hungUp',granted:false};
    const rows=[{kind:'begin',source:'B',epoch:relaunch.epoch},ended,{kind:'end'}];
    files.push(rows);
    assert.equal(acceptance(trial).status,'pass');
    ended.fresh=false;
    assert.equal(acceptance(trial).status,'inconclusive');
    ended.fresh=true;
    relaunch.samples[0].states.push('join');
    assert.equal(acceptance(trial).status,'fail');
    relaunch.samples[0].states.pop();
    for (const event of [{kind:'render',granted:true},{kind:'input',reason:'started'},{kind:'publish'},
        {kind:'signature',reason:'required',granted:true}]) {
        rows.splice(1,0,event);
        assert.equal(acceptance(trial).status,'fail');
        rows.splice(1,1);
    }
});

test('limits compare only equivalent windows against the matching v0.4 build',()=>{
    assert.equal(limitsFor('standard','A').cpu7Ms,2058);
    assert.equal(limitsFor('instrumented','A').cpu7Ms,2013);
    assert.deepEqual(limitsFor('instrumented','A'),limitsFor('instrumented','C'));
    assert.deepEqual(limitsFor('instrumented','B'),limitsFor('instrumented','D'));
    assert.deepEqual(limitsFor('instrumented','E'),{});
    assert.deepEqual(Object.keys(limitsFor('instrumented','F')).sort(),['cpu7Ms','observedLiveMs']);
});

test('app timing keeps aligned bounds when an independent observer is delayed',()=>{
    const rows=[
        {label:'Call 1 · grant to Live update',a:'776–780 ms',b:'775–779 ms'},
        {label:'Call 1 · grant to observed Live',a:'1217 ms',b:'1524 ms',quality:['Bounded','Delayed']},
        {label:'Call 1 · revocation to observed idle',a:'1886 ms',b:'674 ms',quality:['Delayed','Bounded']},
        {label:'Call 1 · revocation to enabled call control',a:'13–19 ms',b:'17–21 ms'},
        {label:'Call 1 · final approval on backend',a:'1.1 ms'}
    ];
    const result=timingEvidence({scenario:'A',variant:'instrumented'},rows);
    assert.deepEqual(result.app.live,['776–780 ms','775–779 ms']);
    assert.deepEqual(result.app.ready,['13–19 ms','17–21 ms']);
    assert.deepEqual(result.screen.live,['Bounded','Delayed']);
    assert.equal(result.backend.finalApproval,'1.1 ms');
    assert.equal(result.screenStatus,'delayed');
    assert.ok(result.missing.includes('incoming.A'));
    const standard=timingEvidence({scenario:'A',variant:'standard'},rows.slice(1,3));
    assert.equal(standard.app,null);
    assert.equal(standard.screenStatus,'delayed');
    assert.equal(timingEvidence({scenario:'B',variant:'standard'},rows).screenStatus,'incomplete');
});

test('decline and ending while absent never invent audio or rejoin timing',()=>{
    const rows=[
        {label:'Call 1 · creation to decline',a:'3167 ms'},
        {label:'Call 1 · revocation to observed idle',a:'72 ms',b:'94 ms',quality:['Bounded','Bounded']},
        {label:'Call 1 · revocation to enabled call control',a:'8–12 ms',b:'4–7 ms'}
    ];
    const decline=timingEvidence({scenario:'E',variant:'instrumented'},rows);
    assert.equal(decline.screenStatus,'bounded');
    assert.deepEqual(decline.missing,[]);
    assert.equal(decline.app.live,undefined);
    assert.equal(decline.backend.decline,'3167 ms');
    const away=timingEvidence({scenario:'F',variant:'instrumented'},rows);
    assert.equal(away.app.rejoin,undefined);
    assert.ok(away.missing.includes('micStopped.A'));
    assert.ok(!away.missing.includes('micStopped.B'));
});

test('clean deletion and successful absent retry both pass',()=>{
    for (const retry of [true,false]) assert.equal(acceptance(fixture('instrumented',retry)).status,'pass');
});
test('pending or unrelated cleanup and missing final evidence never pass',()=>{
    for (const change of [
        rows=>{rows.at(-2).count=1;},rows=>{delete rows.at(-2).count;},rows=>{rows.at(-3).closure=true;},
        rows=>{rows.at(-3).removal=true;},rows=>{rows.at(-4).call='other';},rows=>{rows.at(-4).attempt=9;},
        rows=>{rows.at(-3).retryMs=1000;},rows=>{rows.at(-4).reason='failed';},
        rows=>{rows.at(-3).reason='failed';},rows=>{rows.splice(-3,1);}
    ]) {
        const f=fixture();
        change(f.files[0]);
        assert.equal(acceptance(f).status,'inconclusive');
    }
});
test('approval decisions require distinct authenticated slots and the same operation',()=>{
    const f=fixture();
    f.files[0].filter(e=>e.kind==='auth')[1].slot=1;
    assert.equal(acceptance(f).checks.approvals,'fail');
    f.grant.op=99;
    assert.equal(acceptance(f).checks.approvals,'inconclusive');
});
test('unconfirmed shutdown, later input, retained engine and old process cannot prove peer stop',()=>{
    const f=fixture(), b=f.files[2];
    b[3].reason='unconfirmed';
    assert.equal(acceptance(f).checks.shutdownB,'inconclusive');
    b[3].reason='confirmed';
    b[2].running=true;
    assert.equal(acceptance(f).status,'fail');
    b[2].running=false;
    b.splice(-1,0,{kind:'input',reason:'success',seq:5});
    assert.equal(acceptance(f).status,'fail');
    const previous=f.data.segments[1];
    previous.processLost=4000;
    f.data.segments.push({...previous,processLost:undefined,epoch:'new',start:6000});
    assert.equal(acceptance(f).checks.shutdownB,'inconclusive');
    f.files.push(b.filter(e=>e.kind!=='input').map(e=>({...e,epoch:'new'})));
    assert.equal(acceptance(f).checks.shutdownB,'pass');
});
test('Standard requires both idle observations and independent counts, without internal claims',()=>{
    const f=fixture('standard');
    const result=acceptance(f);
    assert.equal(result.status,'pass');
    assert.equal(result.engineEvidence,'unavailable');
    assert.equal(result.physicalMicrophone,'unverified');
    for (const key of ['rooms','participants','microphones']) {
        const {provider}=f.data.release;
        provider[key]=1;
        assert.equal(acceptance(f).status,'fail');
        provider[key]=0;
    }
    f.data.segments[0].samples.at(-1).states=['live'];
    assert.notEqual(acceptance(f).status,'pass');
    f.data.release.provider.epoch='stale';
    assert.equal(acceptance(f).checks.provider,'inconclusive');
    f.data.release.enrollment='fail';
    assert.equal(acceptance(f).status,'fail');
});
test('provider check rejects restarts and malformed snapshots and retries nonzero counts',async()=>{
    const node={source:'N',boot:'boot',epoch,launch:'launch'};
    const trial={run,launches:[node],profile:{enrollment:'iphone17'}};
    const status={ready:true,port:8787,phones:false,enrollment:'iphone17',boot:'boot',callRunning:false,
        active:{run,epoch,launch:'launch'}};
    const zero='Rooms: 0 | Participants: 0 | Active microphones: 0';
    let n=0;
    const probe=await providerSnapshot(trial,async()=>status,async()=>++n===1?zero.replace('0','1'):zero,2000);
    assert.equal(n,2);
    assert.equal(probe.rooms,0);
    assert.equal(await providerSnapshot(trial,async()=>status,async()=>'unknown',20),undefined);
    assert.equal(await providerSnapshot(trial,async()=>status,async()=>{status.boot='changed'; return zero;}),undefined);
});

test('controller seals missing provider evidence once and rejects other scopes',async t=>{
    const root=realpathSync(mkdtempSync(join(tmpdir(),'sc-release-')));
    t.after(()=>rmSync(root,{recursive:true,force:true}));
    const c=new Controller(root);
    const r=c.lib.create({mode:'simulator',variant:'standard',enrollment:'default',ports:[8787,7880,7882]},1);
    const monitor=new Monitor(r);
    c.monitors.set(r.run,monitor);
    const request={run:r.run,action:'releaseCheck',enrollment:'pass'};
    await assert.rejects(c.act(request),/invalid-release-check/);
    r.profile.enrollment='iphone17';
    await assert.rejects(c.act({...request,enrollment:'unexpected'}),/invalid-release-check/);
    assert.equal(monitor.data.measurementEnd,undefined);
    assert.deepEqual(await c.act(request),{recorded:true});
    await assert.rejects(c.act(request),/invalid-release-check/);
    await c.stop(r);
    const bytes=readFileSync(join(root,r.run,'performance.json'));
    assert.equal(digest(bytes),r.performance);
    const saved=JSON.parse(bytes);
    assert(saved.measurementEnd<=saved.stop);
    assert.deepEqual(saved.release,{enrollment:'pass'});
});

// Exercise the actual verified-revision reader, including its exit status and
// retained timing rows, with a disposable library and no simulator or provider.
test('strict CLI preserves measurements and blocks incomplete releases, historical reads remain usable',t=>{
    const root=realpathSync(mkdtempSync(join(tmpdir(),'sc-acceptance-')));
    t.after(()=>rmSync(root,{recursive:true,force:true}));
    const dir=join(root,run);
    mkdirSync(dir);
    for (const mode of ['passed','pending','legacy','instrumented','unsafe','overBudget']) {
        const external=!['instrumented','unsafe'].includes(mode);
        const {files,data}=fixture(external?'standard':'instrumented');
        for (const rows of files.slice(1)) {
            const {source,epoch}=rows[0];
            rows.unshift({kind:'begin',source,epoch,mode:'simulator',os:'27.2',build:image});
            for (const [i,e] of rows.entries()) {
                const ms=i<2?1000*i:10000+i;
                Object.assign(e,{v:1,run,seq:i+1,wall:1000+ms,ms});
            }
        }
        if (mode==='unsafe') files[1].find(e=>e.kind==='engine').mic=true;
        if (mode==='overBudget') {
            for (const segment of data.segments) for (const sample of segment.samples) sample.cpuMs*=20;
        }
        if (mode==='pending') files[0].at(-2).count=1;
        if (mode==='legacy') {
            delete data.release;
            delete data.liveHeading;
            delete data.measurementEnd;
        }
        const inventory=[{source:'N',epoch,status:'verified',received:image},
            ...data.segments.map(({epoch,source})=>({epoch,source,external,
                ...(!external?{received:image,status:'verified'}:{})}))];
        const result=merge(files.map(rows=>rows.map(e=>JSON.stringify(e)+'\n').join('')));
        publish(join(dir,mode),result,{run,number:1,inventory,mode:'simulator',variant:data.variant,
            image,observations:data});
        const hash=digest(readFileSync(join(dir,mode,'manifest.json')));
        writeFileSync(join(dir,'run.json'),JSON.stringify({run,number:1,stop:{at:data.stop},
            profile:{mode:'simulator',variant:data.variant,image},revisions:[{out:mode,digest:hash,revision:1}]}));
        const check=(strict,extra={},flags=[])=>spawnSync(process.execPath,['scripts/release-results.mjs',...flags,run],
            {cwd:join(import.meta.dirname,'..'),encoding:'utf8',env:{SC_LIBRARY:root,SC_REQUIRE_ACCEPTANCE:strict,...extra}});
        const evaluation=check('1');
        const passed=['passed','instrumented','overBudget'].includes(mode);
        assert.equal(evaluation.status,passed?0:1,evaluation.stderr+evaluation.stdout);
        assert.equal(JSON.parse(evaluation.stdout).timing,undefined);
        const {trials:[row]}=JSON.parse(evaluation.stdout);
        assert.equal(row.readerVersion,2);
        const current=check('1',{},['--v3']);
        assert.equal(current.status,passed?0:1,current.stderr+current.stdout);
        const [verified]=JSON.parse(current.stdout).trials;
        assert.equal(verified.readerVersion,3);
        assert.equal(verified.security.protectedMedia,'unverified');
        assert.equal(verified.revisionDigest,hash);
        assert.equal(verified.run,run);
        assert.equal(verified.security.status,row.security.status);
        assert.equal(row.cpu7Ms,mode==='overBudget'?2800:140);
        assert.equal(row.performance.status,'pass');
        assert.equal(row.security.status,passed?'pass':mode==='unsafe'?'fail':'inconclusive');
        if (mode==='passed') {
            const slow=check('1',{SC_MAX_CPU7MS:'100'});
            assert.equal(slow.status,1);
            const trial=JSON.parse(slow.stdout).trials[0];
            assert.equal(trial.performance.status,'fail');
            assert.equal(trial.security.status,'pass');
        }
        if (mode==='legacy') assert.equal(check('0').status,0);
        if (mode==='overBudget') {
            const expanded=spawnSync(process.execPath,['scripts/release-results.mjs','--expanded',run],
                {cwd:join(import.meta.dirname,'..'),encoding:'utf8',env:{SC_LIBRARY:root,SC_MAX_CPU7MS:'9999'}});
            assert.equal(expanded.status,1);
            const [trial]=JSON.parse(expanded.stdout).trials;
            assert.deepEqual(trial.performance.overLimit,['cpu7Ms']);
            assert.equal(trial.security.status,'pass');
            const [timing]=JSON.parse(expanded.stdout).timing;
            assert.equal(timing.app,null);
            assert.equal(timing.screenStatus,'bounded');
            assert.equal(timing.test,trial.test);
        }
        assert.equal(digest(readFileSync(join(dir,mode,'manifest.json'))),hash);
    }
});

// Publish real hashed revisions. Keep the interrupted phone's missing footer.
const sample=(request,state,until=request+10)=>({request,until,at:request,states:[state],rssKiB:1024});
function interrupted(scenario) {
    const away=scenario==='F';
    const trial=fixture(away?'instrumented':'standard');
    const {files,data,created}=trial, [backend]=files;
    created.slot=2;
    backend.find(e=>e.route==='hangup').slot=1;
    const [a,b]=data.segments;
    b.processLost=8550;
    a.samples=a.samples.slice(0,9);
    b.samples=b.samples.slice(0,9);
    const reopened={source:'B',epoch:'c'.repeat(32),build:image,start:away?13500:9000,samples:[]};
    data.segments.push(reopened);
    a.samples.push(sample(8700,'paused'));
    if (away) {
        for (const e of backend) if (e.wall>=9999) e.wall+=3000;
        a.samples.push(sample(13500,'ready'));
        reopened.samples.push(sample(13700,'ready'));
        const begin={kind:'begin',wall:1000};
        const progress={kind:'firstProgress',call,op:7,reason:'confirmed',wall:2500};
        files[1]=[begin,progress,{kind:'peerPause',call,reason:'confirmed',mic:false,wall:8700},
            ...[9600,10600].map(wall=>({kind:'outgoing',wall,streams:1,track:1,packets:10,sampleUs:wall*1000})),
            {kind:'tap',reason:'end',call,wall:11100},
            ...files[1].slice(1).map((e,i)=>({...e,wall:13100+i}))];
        files[2]=[{...begin},{...progress}];
        files.push([{kind:'begin',wall:13500},{kind:'applied',call,ended:true,termination:'hungUp',
            granted:false,fresh:true,wall:13600},{kind:'end',drops:0,wall:14400}]);
    } else {
        for (const s of [a,reopened]) s.samples.push(sample(9650,'live'),sample(10500,'ready'));
        reopened.samples.unshift(sample(9050,'join'));
        backend.push(...tokenEvents(2,40,9200),...[1,2].map(slot=>({kind:'audioRenewed',
            slot,call,epoch,wall:9300+slot*100,source:'N'})));
    }
    backend.push(...tokenEvents(1,20,1500),...tokenEvents(2,30,1550));
    backend.sort((x,y)=>x.wall-y.wall);
    return trial;
}

function readFixture(t,trial,mutate=()=>{},...options) {
    const root=realpathSync(mkdtempSync(join(tmpdir(),'sc-reader-')));
    t.after(()=>rmSync(root,{recursive:true,force:true}));
    const dir=join(root,run);
    mkdirSync(dir);
    const {files,data}=trial;
    const inventory=[{source:'N',epoch,status:'verified',received:image},
        ...data.segments.map(({epoch,source,processLost})=>({epoch,source,...(data.variant==='standard'?
            {external:true}:{status:'verified',received:image,...(processLost?{loss:true,interrupted:true}:{})})}))];
    mutate({files,data,inventory});
    for (const [i,rows] of files.entries()) {
        const {source,epoch}=inventory[i];
        for (const [j,e] of rows.entries()) {
            const wall=e.wall??(e.kind==='applied'?11000:e.kind==='end'?14000:1000+j);
            if (i && e.kind==='begin') Object.assign(e,{mode:'simulator',os:'27.2',build:image});
            Object.assign(e,{source,epoch,run,v:1,seq:j+1,wall,ms:wall-1000});
        }
    }
    const result=merge(files.map(rows=>rows.map(e=>JSON.stringify(e)+'\n').join('')));
    publish(join(dir,'rev'),result,{run,number:1,inventory,mode:'simulator',variant:data.variant,
        image,observations:data});
    const hash=digest(readFileSync(join(dir,'rev','manifest.json')));
    writeFileSync(join(dir,'run.json'),JSON.stringify({run,number:1,stop:{at:data.stop},
        profile:{mode:'simulator',variant:data.variant,image},revisions:[{out:'rev',digest:hash,revision:1}]}));
    const p=spawnSync(process.execPath,['scripts/release-results.mjs','--expanded',...options,run],
        {cwd:join(import.meta.dirname,'..'),encoding:'utf8',env:{SC_LIBRARY:root}});
    assert.equal(digest(readFileSync(join(dir,'rev','manifest.json'))),hash);
    return {code:p.status,error:p.stderr,trial:p.stdout?JSON.parse(p.stdout).trials[0]:null};
}

test('expanded CLI binds E signing and F tokens, loss and post-pause publication to the correct launches',t=>{
    for (const fixture of [decline(),interrupted('F')]) {
        const r=readFixture(t,fixture);
        assert.equal(r.code,0,r.error+JSON.stringify(r.trial));
    }
    const legacy=readFixture(t,decline(),({files})=>
        files[2].splice(1,0,{kind:'signature',reason:'required',op:4,granted:true}),'--historical');
    assert.equal(legacy.code,0,legacy.error);
    assert.equal(legacy.trial.readerVersion,2);
    for (const [scenario,change,issue] of [
        ['E',({files})=>files[2].splice(1,0,{kind:'signature',reason:'required',op:4,granted:true}),'fail'],
        ['E',({files})=>files[0].splice(7,0,{kind:'auth',route:'approve',slot:2,op:50,wall:2000}),'fail'],
        ['F',({files})=>files[0].find(e=>e.route==='token' && e.slot===2).slot=1,'fail'],
        ['F',({files})=>files[1].splice(4,0,{kind:'publish',reason:'success',wall:10000}),'fail'],
        ['F',({inventory})=>Object.assign(inventory[3],{loss:true,interrupted:true}),'unexpected-log-loss'],
        ['F',({inventory})=>inventory[3].epoch='d'.repeat(32),'unexpected-log-loss'],
        ['F',({files})=>files[3].pop(),'unexpected-log-loss'],
        ['F',({inventory})=>inventory[1].loss=true,'unexpected-log-loss'],
        ['F',({inventory})=>inventory.push({...inventory[2]}),'unexpected-log-loss']
    ]) {
        const r=readFixture(t,scenario==='E'?decline():interrupted('F'),change);
        assert.equal(r.code,1,issue);
        assert.ok(r.error.includes(issue) || r.trial?.security.recoveryIssue===issue ||
            r.trial?.security.status===issue,JSON.stringify(r));
    }
});

test('expanded CLI checks all Live reads after pause, separating overlap from a known early read',t=>{
    for (const [request,until,status] of [[9501,9510,'pass'],[9500,9510,'inconclusive'],
        [9495,9505,'inconclusive'],[9300,9400,'fail'],[9100,9150,'fail']]) {
        const r=readFixture(t,interrupted('B'),({data})=>
            data.segments[0].samples.splice(-2,0,sample(request,'live',until)));
        assert.equal(r.trial?.security.status,status,r.error+JSON.stringify(r.trial));
        assert.equal(r.trial.readerVersion,3);
        assert.equal(r.trial.performance.status,'pass');
        assert.equal(r.code,status==='pass'?0:1);
    }
    const old=readFixture(t,interrupted('B'),({data})=>
        data.segments[0].samples.splice(-2,0,sample(9495,'live',9505)),'--historical');
    assert.equal(old.code,0,old.error);
    assert.equal(old.trial.readerVersion,2);
    const gap=readFixture(t,interrupted('B'),({data})=>
        data.segments[0].samples.splice(-3,0,sample(8520,'paused'),sample(8535,'live')));
    assert.equal(gap.trial.security.status,'fail');
});

test('v3 ordering requires positive proof for input and both endpoints of the same protected attempt',async()=>{
    const {ordered,protectedMilestones}=await import('./assertions-v3.mjs');
    const ready={low:990,high:1000};
    for (const [low,high,status] of [[980,989,'fail'],[980,990,'inconclusive'],[995,1005,'inconclusive'],
        [1000,1000,'inconclusive'],[1001,1002,'pass']]) assert.equal(ordered(ready,{low,high}),status);
    const scope={call,generation:1,epochs:{A:'first',B:'second'}};
    const events=['A','B'].flatMap(source=>['peerVerified','tlsFinished','contextAccepted','bound','armed',
        'probeAuthenticated','ready','active','input','protectedSend','authenticatedReceive','live'].map((kind,i)=>({
            source,epoch:scope.epochs[source],generation:1,call,kind,seq:i+1,status:'pass'})));
    const check=rows=>protectedMilestones(scope,rows);
    assert.equal(check(events),'pass');
    const active=events.find(e=>e.source==='B' && e.kind==='active');
    for (const event of events)
        assert.equal(check(events.filter(e=>e!==event)),'inconclusive',event.source+' '+event.kind);
    for (const patch of [{epoch:'first'},{generation:2},{status:'delayed'},{status:'inapplicable'}])
        assert.equal(check(events.map(e=>e===active?{...e,...patch}:e)),'inconclusive');
    assert.equal(check(events.map(e=>e===active?{...e,status:'fail'}:e)),'fail');
    assert.equal(check([{...active,kind:'input',seq:1},...events]),'fail');
    assert.equal(check(events.map(e=>e===active?{...e,seq:e.seq+2}:e)),'fail');
});

// Exercise the analyzer's actual four-timestamp alignment on both processes.
function instrumentedReturn({mirror=false,publishAt=10400,liveAt=11200,receipt=false,earlyInput=false}={}) {
    const t=interrupted('F');
    const [server,phone,,returning]=t.files;
    const [survivor,,reopened]=t.data.segments;
    if (mirror) {
        for (const s of t.data.segments) s.source=s.source==='A'?'B':'A';
        t.created.slot=1;
        server.find(e=>e.route==='hangup').slot=2;
    }
    const slot=source=>source==='A'?1:2;
    reopened.start=9800;
    reopened.samples=[sample(9900,'join'),sample(11300,'live'),sample(13500,'ready')];
    survivor.samples.splice(-1,0,sample(11300,'live'));
    server.push(...tokenEvents(slot(reopened.source),40,10000),
        {kind:'audioRenewed',slot:1,call,wall:10950},{kind:'audioRenewed',slot:2,call,wall:11000});
    function exchange(rows,label,at,op) {
        const req=op.toString().repeat(12), route='state';
        const context={route,op,req,label,link:'linked'};
        rows.push({kind:'send',wall:at,route,req,call},{kind:'response',route,req,status:200,wall:at+6});
        server.push({...context,kind:'receipt',wall:at+2},{...context,kind:'auth',slot:slot(label),wall:at+3},
            {...context,kind:'reply',status:200,wall:at+4},{...context,kind:'finish',status:200,wall:at+4});
    }
    const [begin,progress]=phone, stop=phone.slice(6);
    returning.splice(0,returning.length,{...begin,wall:9800},{kind:'publish',reason:'success',call,wall:publishAt},
        {...progress,wall:10800},{kind:'render',call,live:true,wall:11200},...structuredClone(stop));
    phone.splice(5,1,{kind:'incoming',track:1,wall:8200},
        ...[10450,10550,10650].map((wall,i)=>({kind:'incoming',track:2,streams:1,packets:i,wall,sampleUs:wall*1000})),
        {kind:'applied',call,granted:true,fresh:true,ended:false,wall:10700},
        {kind:'input',reason:'started',wall:10750},{kind:'peerResume',reason:'confirmed',call,mic:true,wall:10800});
    exchange(phone,survivor.source,receipt?10997:10100,50);
    if (earlyInput) phone.push({kind:'input',reason:'started',wall:10150});
    phone.push({kind:'render',call,live:true,wall:liveAt},{kind:'render',call,live:true,wall:11400});
    exchange(returning,reopened.source,10200,60);
    for (const rows of [server,phone,returning]) rows.sort((a,b)=>a.wall-b.wall);
    return t;
}

test('instrumented B and D distinguish early, ambiguous and causally ordered recovery through the CLI',t=>{
    for (const [options,status] of [[{},'pass'],[{mirror:true},'pass'],[{publishAt:10800},'fail'],
        [{publishAt:10750},'inconclusive'],[{liveAt:11000},'inconclusive'],[{liveAt:10900},'fail'],
        [{liveAt:11003,receipt:true},'pass'],[{publishAt:10750,liveAt:10900},'fail'],[{earlyInput:true},'fail']]) {
        const r=readFixture(t,instrumentedReturn(options));
        assert.equal(r.trial?.security.status,status,JSON.stringify({options,...r}));
        assert.equal(r.trial.scenario,options.mirror?'D':'B');
        assert.equal(r.trial.interruptedTail,'unknown');
        assert.equal(r.trial.performance.status,'pass');
        assert.equal(r.code,status==='pass'?0:1);
    }
});
