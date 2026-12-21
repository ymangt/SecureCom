import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, realpathSync, rmSync, writeFileSync, readFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { spawnSync } from 'node:child_process';
import { acceptance, pausedCounter } from './release-acceptance.mjs';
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
    for (const mode of ['passed','pending','legacy','instrumented','unsafe']) {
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
        const check=(strict,extra={})=>spawnSync(process.execPath,['scripts/release-results.mjs',run],
            {cwd:join(import.meta.dirname,'..'),encoding:'utf8',env:{SC_LIBRARY:root,SC_REQUIRE_ACCEPTANCE:strict,...extra}});
        const evaluation=check('1');
        const passed=['passed','instrumented'].includes(mode);
        assert.equal(evaluation.status,passed?0:1,evaluation.stderr+evaluation.stdout);
        const {trials:[row]}=JSON.parse(evaluation.stdout);
        assert.equal(row.cpu7Ms,140);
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
        assert.equal(digest(readFileSync(join(dir,mode,'manifest.json'))),hash);
    }
});
