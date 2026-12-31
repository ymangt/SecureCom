import assert from 'node:assert/strict';
import {test} from 'node:test';
import {mkdirSync, mkdtempSync, rmSync, writeFileSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {basename, join} from 'node:path';
import {verifyEndpoint, verifyFiles, verifyRun} from './verify-initial-audio.mjs';

const quiet = {checkpoint:'accepted',outcome:'closed',generation:0,released:false,
    sealed:0,sent:0,received:0,inserted:0};

function sample() {
    const step = {generation:1,capture:false,system:false,render:false,sent:4,received:3,inserted:0,probes:3};
    return {
        ready:{ms:0,permission:true},accepted:{ms:10,off:true},joining:{ms:11},
        'stage-6':{...step,ms:16},'stage-10':{...step,ms:21,capture:true,system:true},
        input:{ms:21,probeSends:4,probeReceives:3,sealed:4,cutoffReceived:3,confirmed:true,
            beforeCapture:false,beforeSystem:false,beforeRender:false,beforeInserted:0,
            sent:4,received:3,inserted:0,permission:true},
        progress:{ms:120,sent:7,received:7,inserted:3,render:true,inputRoute:true,outputRoute:true,monitored:true},
        closed:{ms:260,off:true,reason:"hungUp",checkpoint:'released',outcome:'closed',generation:1,
            released:true,sealed:8,sent:8,received:8,inserted:4}
    };
}

test('application evidence keeps pre-input, both post-cutoff directions and confirmed stop separate',()=>{
    const check = s=>verifyEndpoint('cold',s);
    check(sample());
    for (const [key,field,value,reason] of [
        ['closed','reason','canceled',/terminal action/],
        ['closed','released',false,/retired release/],['closed','checkpoint','unexpected',/retirement checkpoint/],
        ['closed','generation',2,/retired generation/],['closed','outcome','unexpected',/retirement outcome/],
        ['closed','sealed',7,/count/],['closed','received',6,/count/],['closed','inserted',2,/count/],
        ['progress','monitored',false,/authenticated monitoring/],
        ['stage-6','system',true,/input barrier/],['stage-6','capture',true,/capture barrier/],
        ['stage-6','render',true,/render barrier/],['stage-6','inserted',1,/early insertion/],
        ['stage-10','generation',2,/generation/],['stage-10','system',false,/input barrier/],
        ['input','permission',false,/permission/],['input','probeSends',1,/count/],
        ['input','probeReceives',1,/count/],['input','ms',12,/out-of-order/],
        ['input','confirmed',false,/receipt/],['input','sealed',5,/drain/],
        ['input','beforeRender',true,/before confirmation/],['input','beforeSystem',true,/before confirmation/],
        ['input','beforeCapture',true,/before confirmation/],['input','beforeInserted',1,/before confirmation/],
        ['stage-10','sent',7,/release counters/],['progress','received',4,/count/],
        ['progress','sent',5,/count/],['progress','inserted',1,/count/],
        ['progress','inputRoute',false,/system audio route/],['progress','outputRoute',false,/system audio route/],
        ['progress','render',false,/renderer admission/],['progress','received',1,/count/]
    ]) {
        const copy=sample();
        copy[key][field]=value;
        assert.throws(()=>check(copy),reason);
    }
    const late=sample();
    late.progress.ms=late.input.ms+4000;
    late.closed.ms=late.progress.ms+1;
    assert.throws(()=>check(late),/startup deadline/);
    for (const key of ['ready','accepted','joining','stage-10','input','progress','closed']) {
        const copy=sample();
        delete copy[key];
        assert.throws(()=>check(copy));
    }
    const open=sample();
    open.closed.off=false;
    assert.throws(()=>check(open));
});

test('the endpoint checker rejects unrelated data, even with enough progress',()=>{
    for (const key of Object.keys(sample())) {
        const copy=sample();
        copy[key].session='private-test-value';
        assert.throws(()=>verifyEndpoint('warm',copy),/unexpected field/);
    }
});

test('denied and replaced attempts cannot claim any input',()=>{
    const off={ready:{ms:1,permission:false},accepted:{ms:3,off:true},denied:{ms:4,off:true},closed:{ms:5,off:true,reason:"canceled",...quiet}};
    verifyEndpoint('denied',off);
    assert.throws(()=>verifyEndpoint('denied',{...off,input:sample().input}),/unexpected input/);
    const replacement={...off,ready:{ms:1,permission:true},joining:{ms:3},refused:{ms:4},
        closed:{...off.closed,generation:1,checkpoint:'activation',sealed:4,sent:4,received:3},
        'stage-6':{...sample()['stage-6'],ms:4}};
    delete replacement.denied;
    verifyEndpoint('replacement',replacement);
    assert.throws(()=>verifyEndpoint('replacement',{...replacement,input:sample().input}),/unexpected input/);
    assert.throws(()=>verifyEndpoint('replacement',sample()));
});

function firstCall() {
    const one={tokens:1,renewals:0,grants:3};
    return {scenario:'cold',restart:true,launchToCallMs:1000,bootToLaunchMs:{A:12,B:0},
        completed:true,ended:true,clean:true,replacement:false,clients:[{...one},{...one}],provider:{open:1,issue:2,closed:1,rooms:1,participants:2},
        requests:{call:1,hangup:1,approve:2,challenge:2,approvalRecord:4,relayPull:8,relayPush:8,token:2,presence:2,state:10,directory:2}};
}

test('two actual clients, correct startup group and one initial token each are required',()=>{
    const run=firstCall();
    const one=run.clients[0];
    verifyRun(run);
    for (const [change,reason] of [
        [r=>{r.clients[1].token='private-test-value';},/unexpected field/],
        [r=>{r.provider.roomID='private-test-value';},/unexpected field/],
        [r=>{r.callID='private-test-value';},/unexpected field/],
        [r=>{r.requests.reply='private-test-value';},/unexpected field/],
        [r=>{r.clients[1].grants=2;},/fresh decision/],
        [r=>{r.clients[0].tokens=2;},/token continuity/],
        [r=>{r.clients[1].renewals=1;},/unmonitored renewal/],
        [r=>{r.provider.rooms=2;},/room continuity/],
        [r=>{r.provider.participants=1;},/participant continuity/],
        [r=>{r.provider.closed=0;},/room closure/],
        [r=>{r.completed=false;},/hosted executions/],
        [r=>{r.ended=false;},/app-initiated shutdown/],
        [r=>{r.requests.hangup=0;},/client End/],
        [r=>{r.requests.state=5;},/service reads/],
        [r=>{delete r.requests.directory;},/service reads/],
        [r=>{r.clean=false;},/service shutdown/],
        [r=>{delete r.bootToLaunchMs.A;},/boot boundary/],
        [r=>{r.scenario='warm';r.restart=false;},/boot boundary/]
    ]) {
        const copy=structuredClone(run);
        change(copy);
        assert.throws(()=>verifyRun(copy),reason);
    }
    const warm={...run,scenario:'warm',restart:false,bootToLaunchMs:{}};
    verifyRun(warm);
    const replacement={...warm,scenario:'replacement',replacement:true,clients:[{...one,grants:2},{...one,grants:1}],
        provider:{...run.provider,issue:3,open:3}};
    verifyRun(replacement);
    assert.throws(()=>verifyRun({...replacement,clients:[one,{...one,grants:2}]}),/replacement before release/);
    assert.throws(()=>verifyRun({...warm,scenario:'cold'}));
    assert.throws(()=>verifyRun({...warm,clients:[one]}));
});

test('stages cannot omit flags, roll back counts or lose the probes at release',()=>{
    for (const [change,reason] of [
        [s=>{delete s['stage-10'].render;},/renderer state/],
        [s=>{s['stage-6'].sent=5;},/counter regression/],
        [s=>{s['stage-6'].received=4;},/counter regression/],
        [s=>{s['stage-10'].probes=1;},/counter regression/],
        [s=>{s['stage-6'].sent=1;},/probe boundary/],
        [s=>{s['stage-6'].probes=1;},/probe boundary/],
        [s=>{s['stage-6'].sent=5;s['stage-10'].sent=s.input.sent=5;},/probe boundary/]
    ]) {
        const copy=sample();
        change(copy);
        assert.throws(()=>verifyEndpoint('cold',copy),reason);
    }
});

test('a denial needs an explicit off observation',()=>{
    const denied={ready:{ms:1,permission:false},accepted:{ms:3,off:true},denied:{ms:4,off:'unknown'},
        closed:{ms:5,off:true,reason:'canceled'}};
    assert.throws(()=>verifyEndpoint('denied',denied),/permission/);
});

function installedCall(t) {
    const root=mkdtempSync(join(tmpdir(),'AudioSetup.'));
    t.after(()=>rmSync(root,{recursive:true,force:true}));
    const dir=join(root,'cold-sample');
    mkdirSync(dir);
    const save=(name,value)=>writeFileSync(join(dir,name),value);
    const boot=side=>'Monitoring boot status for SecureCom-'+basename(root)+'-sim'+side+' (device).\n'+
        'Booting device...\nStatus=4294967295, isTerminal=YES, Elapsed=00:04.\n\tFinished\n';
    const passed="testInitialAudioOnInstalledSimulator]' passed\n** TEST EXECUTE SUCCEEDED **\n";
    save('outcome.json',JSON.stringify(firstCall()));
    for (const side of ['A','B']) {
        for (const [stage,entry] of Object.entries(sample())) save(side+'-'+stage+'.json',JSON.stringify(entry));
        save(side+'.boot',boot(side));
        save(side+'.log',passed);
    }
    const check=()=>verifyFiles(dir);
    return {dir,save,boot,passed,check};
}

test('retirement compares final counts across phones without cancelling opposite differences',t=>{
    const {save,check}=installedCall(t);
    const close=(side,received)=>save(side+'-closed.json',JSON.stringify({...sample().closed,received}));
    for (const side of ['A','B']) {
        const peer=side==='A'?'B':'A';
        close(peer,7);
        assert.equal(check(),'cold');
        close(side,9); // Earlier progress remains at seven. Totals still balance.
        assert.throws(check,/receive surplus/);
        close(side,8);
        close(peer,8);
    }
    assert.equal(check(),'cold');
});

test('first-call evidence requires each matching boot and successful test execution',t=>{
    const {dir,save,boot,passed,check}=installedCall(t);
    assert.equal(check(),'cold');
    for (const side of ['A','B']) {
        save(side+'.boot',boot(side==='A'?'B':'A'));
        assert.throws(check,/boot evidence/);
        save(side+'.boot',boot(side).replace('Finished','Booting'));
        assert.throws(check,/boot evidence/);
        rmSync(join(dir,side+'.boot'));
        assert.throws(check,/boot evidence/);
        save(side+'.boot',boot(side));
        save(side+'.log','** TEST EXECUTE SUCCEEDED **\n');
        assert.throws(check,/hosted execution/);
        save(side+'.log',passed);
    }
    assert.equal(check(),'cold');
    save('other.json','{}');
    assert.throws(check,/unexpected evidence/);
});

test('neither replacement nor release can be verified from a start label alone',()=>{
    const call=sample();
    delete call['stage-6'];
    assert.throws(()=>verifyEndpoint('cold',call),/setup observation/);
    const early={ready:call.ready,accepted:call.accepted,joining:call.joining,
        'stage-1':{...sample()['stage-6'],sent:0,received:0,probes:0},
        refused:{ms:22},closed:{ms:30,off:true,reason:'canceled'}};
    assert.throws(()=>verifyEndpoint('replacement',early),/replacement/);
});
