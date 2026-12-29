import assert from 'node:assert/strict';
import test from 'node:test';
import {merge} from './diagnostics.mjs';
import {privacyCheck,verifyCallService,verifyMicrophoneSettings,verifyResponses,verifyStartup} from './verify-call-attempt.mjs';

// Produce typed, independent synthetic inputs without using the service,
// phone logger or real enrollment. Time advances in causal order.
function fixture() {
    const streams={A:[], B:[], N:[]}, phones=['A','B'];
    const call='f'.repeat(24), op=8, run='e'.repeat(32);
    let ms=0, number=0;
    function emit(source,kind,fields={}) {
        const list = streams[source];
        ms++;
        list.push({v:2, run, source, epoch:'ABN'.indexOf(source).toString().repeat(32),
            seq:list.length+1, ms, wall:1800000000000+ms, kind, ...fields});
    }
    function exchange(label,route,actions,state) {
        const req=(++number).toString(16).padStart(24,'0');
        const phone={route,req,op}, service={route,req,label,op:number,link:'linked'};
        emit(label,'send',{...phone,call});
        emit('N','receipt',service);
        emit('N','auth',{...service,slot:phones.indexOf(label)+1});
        for (const [kind,fields] of actions) emit('N',kind,{...service,call,...fields});
        if (state) emit('N','snapshot',{...service,call,...state});
        emit('N','reply',{...service,status:200});
        emit('N','finish',service);
        emit(label,'response',{...phone,status:200});
        if (state) {
            emit(label,'decoded',{...phone,call,...state});
            emit(label,'applied',{op,call,...state,appliedRequest:req});
        }
    }
    const off={op,call,reason:'confirmed',mic:false,running:false,live:false};
    const active={granted:true,ended:false,required:'verified',peerRequired:'verified'};
    for (const s of Object.keys(streams)) emit(s,'begin',{mode:'fixture',build:'d'.repeat(64),os:'27.2'});
    emit('N','created',{call});
    for (const [i,p] of phones.entries()) {
        const slot=i+1, ticket={challenge:String(slot).repeat(24),deadline:1800000060000};
        emit(p,'audioOff',off);
        exchange(p,'challenge',[['issued',ticket]]);
        emit(p,'approvalSubmission',{call,op,reason:'submitted'});
        exchange(p,'approve',[['consumed',ticket],['decision',{required:'verified'}],['approved',{granted:i===1}]]);
        exchange(p,'approvalRecord',[['recordServed',{slot,reason:'success'}]]);
        emit(p,'authorityResult',{call,op,reason:'confirmed'});
    }
    for (const [i,p] of phones.entries()) {
        exchange(p,'state',[],active);
        exchange(p,'approvalRecord',[['recordServed',{slot:i+1,reason:'success'}]]);
        for (const slot of [1,2]) emit(p,'recordVerification',{op,call,slot,reason:'success'});
        emit(p,'handshake',{call,op,reason:'started'});
        emit(p,'audioOff',off);
        emit(p,'render',{call,mic:false,live:false,fresh:true});
        exchange(p,'relayPush',[['relay',{slot:i+1,reason:'queued',bytes:100,count:100}]]);
    }
    for (const [i,p] of phones.entries()) {
        exchange(p,'relayPull',[['relay',{slot:i+1,reason:'delivered',bytes:100,count:100}]]);
        emit(p,'handshake',{call,op,reason:'confirmed'});
        emit(p,'bilateralAccept',{call,op,reason:'success'});
        emit(p,'audioOff',off);
    }
    emit('N','revoked',{call,termination:'hungUp'});
    for (const p of phones) {
        emit(p,'attemptCanceled',{call,op,reason:'canceled',deadline:1800000035000});
        emit(p,'audioOff',off);
        emit(p,'audioOff',off);
        exchange(p,'state',[],{...active,granted:false,ended:true,termination:'hungUp'});
    }
    for (const s of Object.keys(streams)) emit(s,'end',{drops:0});
    return streams;
}
const encode = rows => rows.map(x=>JSON.stringify(x)+'\n').join('');
const analyze = streams=>merge(Object.values(streams).map(encode)).analysis.attempts[0];
const find = (rows,kind)=>rows.find(e=>e.kind===kind);
const replace = (e,kind='render') => {
    const {v,run,epoch,source,seq,wall,ms,call}=e;
    for (const k of Object.keys(e)) delete e[k];
    Object.assign(e,{v,run,epoch,source,seq,wall,ms,call,kind});
};
test('both local ACCEPTs, checked records, authority, applied state and confirmed close are required',()=>{
    const result=analyze(fixture());
    assert.equal(result.verdict,'bilateral');
    assert(result.off);
    assert.deepEqual(result.endpoints.map(x=>x.slot),[1,2]);
    const streams=fixture();
    replace(find(streams.A,'bilateralAccept'));
    assert.equal(analyze(streams).verdict,'one-sided');
    replace(find(streams.B,'bilateralAccept'));
    assert.equal(analyze(streams).verdict,'unconfirmed');
});
test('missing, duplicate, crossed or contradictory records cannot substantiate bilateral acceptance',()=>{
    const edits=[
        t=>delete t.A, t=>delete t.B, t=>delete t.N,
        t=>t.A.pop(), t=>t.B.at(-1).drops++, t=>t.N.splice(2,1),
        t=>find(t.A,'bilateralAccept').op++,
        t=>find(t.B,'bilateralAccept').call='b'.repeat(24),
        t=>find(t.B,'recordVerification').slot=2,
        t=>find(t.A,'recordVerification').reason='failure',
        t=>find(t.N,'auth').slot=2, t=>find(t.N,'decision').required='invalid',
        t=>find(t.N,'consumed').challenge='4'.repeat(24),
        t=>find(t.N,'recordServed').slot=2, t=>find(t.N,'approved').granted=true,
        t=>find(t.N,'relay').call='c'.repeat(24),
        t=>find(t.B,'applied').granted=false,
        t=>t.B.filter(e=>e.kind==='applied').at(-1).appliedRequest='c'.repeat(24),
        t=>replace(find(t.A,'audioOff')),
        t=>replace(t.A.filter(e=>e.kind==='audioOff').at(-1)),
        t=>replace(find(t.B,'handshake')),
        t=>replace(find(t.A,'render')),
        t=>replace(find(t.B,'attemptCanceled')),
        t=>Object.assign(find(t.B,'render'),{kind:'bilateralAccept',op:8,reason:'success',
            mic:undefined,live:undefined,fresh:undefined}),
    ];
    for (const change of edits) {
        const rows=fixture();
        change(rows);
        assert.notEqual(analyze(rows)?.verdict,'bilateral',String(change));
    }
    const input=Object.values(fixture()).map(encode);
    input[1]+='{';
    assert.equal(merge(input).analysis.attempts[0].verdict,'incomplete');
});
test('an approval needs a fresh display, a single authority outcome and the termination deadline',()=>{
    function insertAuthority(t,reason,after) {
        const phone=t.A;
        const original=find(phone,'authorityResult');
        phone.splice(phone.indexOf(original)+Number(after),0,{...original,reason});
        phone.forEach((e,i)=>e.seq=i+1);
    }
    const lost=fixture();
    insertAuthority(lost,'unknown',false);
    assert.equal(analyze(lost).verdict,'bilateral');
    const changes=[
        t=>find(t.A,'render').fresh=false,
        t=>delete find(t.B,'attemptCanceled').deadline,
        t=>find(t.B,'attemptCanceled').reason='expired',
        t=>delete find(t.N,'approved').granted,
        t=>insertAuthority(t,'expired',false),
        t=>insertAuthority(t,'unknown',true),
        t=>insertAuthority(t,'confirmed',true),
    ];
    const falsePositives=changes.filter(edit=>{
        const t=fixture();
        edit(t);
        return analyze(t).verdict==='bilateral';
    });
    assert.deepEqual(falsePositives.map(String),[]);
});
test('a media observation contradicts a reported off interval',()=>{
    for (const key of ['mic','live','input','running','permission','roomInit','engine','publish']) {
        const streams=fixture(), render=find(streams.A,'render');
        if (['mic','live','input','running'].includes(key)) render[key]=true;
        else replace(render,key);
        const result=analyze(streams);
        assert.equal(result.verdict,'contradiction');
        assert.equal(result.off,false);
    }
});
test('unknown fields, wrong sources and sensitive inputs never pass through the report',()=>{
    assert.throws(()=>merge(['PRIVATE_CANARY\n']),{message:'Invalid evidence'});
    for (const edit of [e=>e.secret='PRIVATE_CANARY',e=>e.reason='PRIVATE_CANARY',e=>e.source='N',
        e=>e.mic=true,e=>e.op=0,e=>e.call='PRIVATE_CANARY',e=>e.kind='relay']) {
        const streams=fixture();
        edit(find(streams.A,'audioOff'));
        assert.throws(()=>analyze(streams),{message:'Invalid evidence'});
    }
});

function restoredLaunch() {
    const call='a'.repeat(24), prior='b'.repeat(24), req='1'.repeat(24), state={req,route:'state'};
    const startup=[
        {kind:'begin'}, {kind:'restoredEnd',call:prior,termination:'canceled'},
        {kind:'scene',call:prior,reason:'active'}, {kind:'render',call:prior,mic:false,live:false,fresh:false},
        {kind:'send',...state}, {kind:'response',...state,status:200,reason:'success'},
        {kind:'decoded',...state,ended:false,granted:false},
        {kind:'applied',appliedRequest:req,ended:false,granted:false},
        {kind:'tap',reason:'start'}, {kind:'applied',call}
    ].map(e=>({...e,source:'A'}));
    const service=['receipt','auth','reply','finish'].map(kind=>
        ({...state,kind,label:'A',link:'linked',...(kind==='reply'?{status:200}:{})}));
    service.push({kind:'created',call});
    return {call,prior,startup,service};
}

test('a restored End belongs only to a cold read of an empty service before the new call',()=>{
    const {call,prior,startup,service}=restoredLaunch();
    assert.equal(verifyStartup(startup,service,call),true);
    assert.equal(verifyStartup(startup.slice(4),service,call),false);
    const edits=[
        p=>p.splice(1,1), p=>p.splice(1,0,p[1]), p=>p[1].call=call, p=>p[2].call='d'.repeat(24),
        p=>p[2].kind='approvalSubmission', p=>p[3].fresh=true, p=>p[3].mic=true,
        p=>p[4].route='hangup', p=>p[5].status=409, p=>p[6].granted=true, p=>p[7].call=prior,
        p=>p[7].appliedRequest='e'.repeat(24), p=>p.splice(6,2), p=>p.push(p[3]),
        p=>p.splice(6,0,{kind:'tap',reason:'start'}), p=>p.splice(5,0,{kind:'send',route:'hangup'}),
        (_,s)=>s.splice(1,1), (_,s)=>s[1].label='B', (_,s)=>s[2].status=409,
        (_,s)=>s.unshift(s.pop()), (_,s)=>s[0].req='e'.repeat(24)
    ];
    for (const edit of edits) {
        const p=structuredClone(startup), s=structuredClone(service);
        edit(p,s);
        assert.throws(()=>verifyStartup(p,s,call),assert.AssertionError,String(edit));
    }
});

test('managed cold launch records collection start before restoring a previous End',()=>{
    const {call,prior,startup,service}=restoredLaunch();
    const onset={kind:'onset',source:'A',reason:'started'};
    const managed=[startup[0],onset,...startup.slice(1)];
    assert.equal(verifyStartup(managed,service,call,true),true);
    assert.equal(verifyStartup([startup[0],onset,...startup.slice(4)],service,call,true),false);
    assert.throws(()=>verifyStartup(managed,service,call),assert.AssertionError);
    assert.throws(()=>verifyStartup(startup,service,call,true),assert.AssertionError);
    for (const change of [
        p=>p[1].reason='attached', p=>p[1].source='B', p=>p[1].kind='tap',
        p=>p[1].call=prior, p=>p[1].call=call, p=>p[1].op=1, p=>p[1].route='state', p=>p[1].mic=true,
        p=>p.splice(1,0,onset), p=>p.splice(3,0,onset), p=>p.splice(2,0,p[2]),
        p=>p.splice(2,0,{kind:'tap',reason:'start'}), p=>p.splice(2,0,p[3]),
        p=>p.splice(2,0,p.splice(1,1)[0]), p=>p[4].mic=true, p=>p[8].granted=true,
        (_,s)=>s.splice(1,1), (_,s)=>s.unshift(s.pop())
    ]) {
        const p=structuredClone(managed), s=structuredClone(service);
        change(p,s);
        assert.throws(()=>verifyStartup(p,s,call,true),assert.AssertionError,String(change));
    }
});

test('paired checks reject other installations polling the lab and unexpected service replies',()=>{
    const check=(action,route,status)=>verifyResponses(action,[{route,status}],{[status]:1});
    verifyResponses('fresh',[],{});
    check('end','state',200);
    check('end','relayPull',409);
    check('offline-end','hangup',503);
    for (const row of [['fresh','state',401],['fresh','state',200],['upgrade','state',401],
        ['end','state',403],['end','approve',409],['end','state',429],['end','hangup',503],
        ['offline-end','state',503],['end','relayPush',500]]) {
        assert.throws(()=>check(...row),assert.AssertionError);
    }
    assert.throws(()=>verifyResponses('end',[{route:'state',status:401}],{}),assert.AssertionError);
    assert.throws(()=>verifyResponses('end',[],{401:1}),assert.AssertionError);
});

test('overlap evidence requires a full wait, a typed conflict and recovery by the same side',()=>{
    const sample=[
        {route:'relayPull',source:'A',disconnected:true,waitMs:6001,time:40},
        {route:'relayPush',source:'B',status:200,time:60},
        {route:'relayPull',source:'A',pending:true,status:409,time:5100},
        {route:'relayPull',source:'A',status:200,time:6150}
    ];
    const check=rows=>verifyResponses('overlap',rows,{200:2,409:1});
    check(sample);
    for (const change of [
        rows=>delete rows[0].disconnected, rows=>delete rows[0].waitMs, rows=>rows[0].waitMs=4000,
        rows=>delete rows[2].pending, rows=>rows[2].source='B', rows=>rows[3].source='B',
        rows=>rows[1].route='state', rows=>rows[2].route='hangup', rows=>rows.push(rows.shift()),
        rows=>rows[3].time=6099, rows=>{ rows[2].time=4800; rows[3].time=6000; }
    ]) {
        const rows=structuredClone(sample);
        change(rows);
        assert.throws(()=>check(rows),assert.AssertionError);
    }
});

test('the disposable privacy check rejects unaliased values without echoing the match',()=>{
    const fields=['callID','challengeID','nonce','payload','spki','mlDsaSignature','data','mlDsaPublicKey'];
    const samples=Object.fromEntries(fields.map(name=>[name,'Raw/'+name+'-Fixture'+'P'.repeat(40)]));
    const check=privacyCheck();
    assert.throws(()=>check.verify(['{}']),/missing/i);
    for (const key of fields) {
        const partial=privacyCheck();
        partial.observe({...samples,[key]:undefined});
        assert.throws(()=>partial.verify(['{}'],'end'),/missing/i);
    }
    check.observe(samples);
    check.verify(['{"kind":"receipt"}','{"kind":"render","mic":false}']);
    for (const value of [...Object.values(samples),'SecureCom approval v3','Bearer FAKE-CREDENTIAL']) {
        const escaped=value.replaceAll('/','\\/');
        assert.throws(()=>check.verify(['{}','{"value":"'+escaped+'"}']),
            error=>error.message==='Sensitive input in disposable call evidence');
    }
});

test('microphone evidence needs one explicit setting per installation',()=>{
    for (const [permission,setting] of [['grant','2'],['revoke','0'],['reset','absent']]) {
        verifyMicrophoneSettings(permission,[setting,setting]);
        for (const values of [setting+setting,[setting],[setting,null],[setting,setting,setting],null]) {
            assert.throws(()=>verifyMicrophoneSettings(permission,values),assert.AssertionError);
        }
        assert.throws(()=>verifyMicrophoneSettings([permission],[setting,setting]),assert.AssertionError);
    }
    assert.throws(()=>verifyMicrophoneSettings('grant',['2','0']),assert.AssertionError);
    assert.throws(()=>verifyMicrophoneSettings('bad',[undefined,undefined]),assert.AssertionError);
});

test('installed call evidence requires explicit closure and matching request totals',()=>{
    const proof={
        action:'end',
        state:{count:0,running:false,granted:false},
        activity:{watchers:1,presence:0,pulls:0,queuedBytes:0,issuing:0,uncertain:0},
        media:{open:0,issue:0,end:0,tcp:0,udp:0},
        routeCounts:{state:2,directory:2,changes:1},
        traffic:{renew:0,session:0,setupLinks:0,peak:0,withheld:0,links:2,requests:[
            {route:'state',time:1,source:'A',status:200},{route:'state',time:2,source:'B',status:200},
            {route:'directory',time:3,status:200},{route:'directory',time:4,status:200},
            {route:'changes',time:5}
        ]},
        statuses:{200:4}
    };
    verifyCallService(proof);
    function retry(...statuses) {
        const copy=structuredClone(proof);
        copy.action='offline-end';
        copy.traffic.offline=2;
        copy.routeCounts.hangup=statuses.length;
        for (const status of statuses) {
            copy.traffic.requests.push({route:'hangup',status,time:copy.traffic.requests.length+1});
            if (status!==undefined) copy.statuses[status]=(copy.statuses[status]??0)+1;
        }
        verifyCallService(copy);
    }
    retry(503,503,200);
    for (const codes of [[503,200],[200,503,503],[503,503,undefined],[503,503,409],[503,200,200]]) {
        assert.throws(()=>retry(...codes),assert.AssertionError);
    }
    function reject(edit) {
        const copy=structuredClone(proof);
        edit(copy);
        assert.throws(()=>verifyCallService(copy),assert.AssertionError);
    }
    for (const key of ['state','activity','media','routeCounts','traffic']) {
        for (const field of Object.keys(proof[key])) {
            reject(x=>delete x[key][field]);
            reject(x=>x[key][field]=null);
        }
    }
    reject(x=>x.state.count=1);
    reject(x=>x.activity.issuing=false);
    reject(x=>x.activity.watchers=3);
    reject(x=>x.routeCounts.state++);
    reject(x=>x.traffic.links--);
    reject(x=>x.traffic.requests[0].source='N');
    reject(x=>delete x.traffic.requests[0].time);
    reject(x=>x.traffic.requests[1].time=0);
    reject(x=>x.traffic.requests.push({route:'call',time:6}));
    reject(x=>{
        x.traffic.requests.push({route:'token',time:6});
        x.routeCounts.token=1;
    });
});
