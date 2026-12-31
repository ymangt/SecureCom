import assert from 'node:assert/strict';
import { test } from 'node:test';
import { generateKeyPairSync, randomBytes, randomUUID, sign } from 'node:crypto';
import { once } from 'node:events';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { createServer, request as httpRequest } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createService } from './server.mjs';
import { capture, randomID } from './diagnostics.mjs';
import { exchanges, valid } from './evidence.mjs';
import { servicePorts } from './phone-policy.mjs';

const version = {protocol:'sc3', suite:'0002'};
const people = ['John', 'Mark'];
const newSPKI = () => generateKeyPairSync('ml-dsa-65').publicKey.export({type:'spki', format:'der'}).toString('base64');
const encode = body => Buffer.from(JSON.stringify(body));

async function service(t, options = {}) {
    const directory = mkdtempSync(join(tmpdir(), 'sc-v3-'));
    const keys = people.map(() => ({
        signing: generateKeyPairSync('ml-dsa-65'),
        comparison: generateKeyPairSync('ec', {namedCurve:'prime256v1'}),
        bearer: randomBytes(32).toString('hex'),
    }));
    const {record = false, ...config} = options;
    const diagnostics = record ? capture(directory,randomID()) : undefined;
    const instance = createService({directory, diagnostics, ...config});
    const {handle, server, shutdown} = instance;
    t.after(async () => {
        await shutdown(300);
        server.closeAllConnections();
        await diagnostics?.close();
        rmSync(directory,{recursive:true,force:true});
    });
    const codes = JSON.parse(readFileSync(join(directory,'setup-codes.json')));
    const auth = i => 'Bearer ' + keys[i].bearer;
    const registrations = keys.map(({signing,comparison,bearer},i) => ({
        code:codes[people[i]], user:people[i], session:bearer,
        mlDsaPublicKey:signing.publicKey.export({format:'der',type:'spki'}).subarray(-1952).toString('base64'),
        ecdsaPublicKey:comparison.publicKey.export({format:'der',type:'spki'}).toString('base64'),
    }));
    const enroll = i => handle('/register', registrations[i]);
    const submit = (i, path, body, timings) => handle('/'+path, {...version,...body}, auth(i), timings);
    const challenge = (i, callID, spki = newSPKI()) => submit(i,'challenge',{callID,spki});
    function signed(i, challenge) {
        const payload = Buffer.from(challenge.payload);
        return {callID:challenge.callID,challengeID:challenge.challengeID,audioLease:'v2',
            mlDsaSignature:sign(null,payload,keys[i].signing.privateKey).toString('base64'),
            ecdsaSignature:sign('sha256',payload,keys[i].comparison.privateKey).toString('base64')};
    }
    const approve = async (i, callID) => submit(i,'approve',signed(i,await challenge(i,callID)));
    async function pair() {
        const {callID} = await submit(0,'call');
        await approve(0,callID);
        await approve(1,callID);
        return callID;
    }
    const token = (i,callID,requestID=randomUUID()) => submit(i,'token',
        {callID,requestID,presence:'v1',recovery:'v1',audioLease:'v2'});
    async function listen() {
        server.listen(0,'127.0.0.1');
        await once(server,'listening');
        return 'http://127.0.0.1:'+server.address().port;
    }
    const post = (i,path,body={},opts={}) => fetch('http://127.0.0.1:'+server.address().port+'/'+path, {
        method:'POST',body:encode({...version,...body}), ...opts,
        headers:{'content-type':'application/json',...(i===null ? {} : {authorization:auth(i)}),...opts.headers},
    });
    await enroll(0);
    const both = () => enroll(1);
    return {...instance, directory, keys, registrations, auth, enroll, submit, both, challenge, signed,
        approve, pair, token, listen, post, diagnostics};
}

test('capabilities, directory, frozen roles and the first accepted slot are separate controls', async t => {
    const s = await service(t);
    const single = await s.submit(0,'directory');
    assert.deepEqual(single,{...version,approvalOrigin:'http://127.0.0.1:8787',mediaOrigin:'ws://127.0.0.1:7880',
        entries:[{slot:1,mlDsaPublicKey:s.registrations[0].mlDsaPublicKey}]});
    await assert.rejects(s.submit(0,'call'), {status:409});
    await s.both();
    const idle = await s.submit(1,'state');
    assert.deepEqual(idle,{...version,ended:false,roomAccess:false,results:{}});
    for (const bad of [{},{protocol:'sc3'},{...version,suite:'0001'},{...version,protocol:'sc2'}]) {
        for (const path of ['call','challenge','approve','token','state']) {
            await assert.rejects(s.handle('/'+path,bad,s.auth(0)),{status:409,message:'Audio protocol upgrade required'});
        }
        assert.deepEqual(await s.submit(0,'state'),idle);
    }
    const initial = await s.submit(1,'call');
    const {callID,descriptor} = initial;
    assert.equal(descriptor.initiatorSlot,2);
    assert.equal(descriptor.callID,callID);
    assert.equal(new Set([callID,descriptor.participant1,descriptor.participant2]).size,3);
    const first = await s.challenge(0,callID);
    assert.equal(first.payload.length,224);
    assert.equal(first.expires-first.issuedAt,60000);
    const body = s.signed(0,first);
    const state = await s.submit(0,'approve',body);
    assert.deepEqual(state.acceptedSlots,[1]);
    assert.equal(state.roomAccess,false);
    const receipt = await s.submit(1,'approvalRecord',{callID,slot:1});
    assert.equal(receipt.mlDsaSignature,body.mlDsaSignature);
    assert.equal(receipt.nonce,first.nonce);
    assert.equal(receipt.slot,1);
    assert.equal(receipt.spki.length,2632);
    assert.ok(!('results' in receipt) && !('ecdsaSignature' in receipt));
    await assert.rejects(s.submit(0,'approvalRecord',{callID,slot:2}),{status:409});
    await assert.rejects(s.token(0,callID),{status:403});
    await assert.rejects(s.submit(0,'relayPull',{callID,after:0}),{status:403});
    const both = await s.approve(1,callID);
    assert.deepEqual(both.descriptor,descriptor);
    assert.deepEqual(both.acceptedSlots,[1,2]);
    assert.deepEqual(await s.submit(0,'approvalRecord',{callID,slot:1}),receipt);
    await assert.rejects(s.handle('/hangup',{callID:randomUUID()},s.auth(1)),{status:409});
    assert.equal((await s.handle('/hangup',{callID,action:'cancel'},s.auth(1))).ended,true);
    await assert.rejects(s.submit(0,'approvalRecord',{callID,slot:1}),{status:409});
});

for (const paired of [false,true]) for (const offset of [-1,0,1]) {
    test(`${paired?'paired':'challenge'} deadline during verification, offset ${offset}`, async t => {
        let now = 1_800_000_000_000;
        const s = await service(t,{now:()=>now});
        await s.both();
        const {callID} = await s.submit(0,'call');
        const deadline = now+60_000;
        if (paired) await s.approve(1,callID);
        if (paired) now += 300;
        const challenge = await s.challenge(0,callID);
        const body = s.signed(0,challenge);
        now = deadline-2;
        // Advance the injected service clock when optional verification finishes.
        const timings = [];
        timings.push = item => {
            if (item.startsWith('ecdsa;')) now = deadline + offset;
            return Array.prototype.push.call(timings,item);
        };
        const request = s.submit(0,'approve',body,timings);
        if (offset<0) {
            const accepted = await request;
            assert.equal(accepted.roomAccess,paired);
            assert.equal(accepted[paired?'audioLeaseRemainingMs':'approvalRemainingMs'],paired ? 35000 : 60000);
            assert.equal((await s.submit(1,'approvalRecord',{callID,slot:1})).acceptedAt,deadline-1);
        } else {
            await assert.rejects(request,{status:paired ? 409 : 403});
            const state = await s.submit(1,'state');
            assert.equal(state.ended,paired);
            assert.notEqual(state.results.John.mlDsa,'verified');
            assert.equal(state.audioLeaseRemainingMs,undefined);
            await assert.rejects(s.submit(0,'approve',body),{status:paired?409:403});
        }
        assert.equal(timings.length,2);
        assert.equal(now,deadline+offset);
    });
}

test('directory exchanges stay private, receipts do not emit snapshots and relay counters are source-specific', async t => {
    const s=await service(t,{record:true});
    await s.both();
    await s.listen();
    assert.equal((await s.post(1,'directory')).status,200);
    const callID=await s.pair();
    const receipt=await s.post(1,'approvalRecord',{callID,slot:1});
    assert.equal(receipt.status,200);
    const raw=Buffer.from('private opaque synthetic message');
    for (const [i,path,body] of [[0,'relayPush',{seq:1,data:raw.toString('base64')}],[1,'relayPull',{after:0}]]) {
        const res=await s.post(i,path,{callID,...body});
        assert.equal(res.status,200);
    }
    assert.equal((await s.post(1,'state',{callID})).status,200);
    assert.ok(await s.diagnostics.close());
    const log=readFileSync(s.diagnostics.file,'utf8');
    const events=log.trim().split('\n').map(JSON.parse);
    assert.ok(events.every(valid));
    assert.deepEqual(events.filter(e=>e.kind==='snapshot').map(e=>e.route),['state']);
    assert.equal(events.filter(e=>e.kind==='relay').length,2);
    for (const e of events.filter(e=>e.kind==='relay')) {
        assert.equal(e.bytes,raw.length);
        assert.equal(valid({...e,source:'A'}),false);
        assert.ok(events.some(a=>a.kind==='auth' && a.op===e.op && a.seq<e.seq && a.slot===e.slot));
    }
    for (const value of [callID,raw.toString(),raw.toString('base64'),s.registrations[0].mlDsaPublicKey,
        s.keys[0].bearer,'directory','register', (await receipt.json()).nonce]) assert.ok(!log.includes(value));
});

test('two independent FIFO directions bound queues, receipts and retries to the active call', async t => {
    const s = await service(t);
    await s.both();
    const callID = await s.pair();
    const push=(i,seq,data)=>s.submit(i,'relayPush',{callID,seq,data});
    const pull=(i,after)=>s.submit(i,'relayPull',{callID,after});
    const full=Buffer.alloc(8192,255).toString('base64');
    for (const i of [0,1]) {
        for (let seq=1;seq<=8;seq++) assert.equal((await push(i,seq,full)).acceptedThrough,seq);
        assert.equal((await push(i,8,full)).acceptedThrough,8);
        await assert.rejects(push(i,9,full),{status:429});
    }
    assert.equal(s.activity().queuedBytes,2*8*8192);
    for (const i of [0,1]) {
        const first=await pull(i,0);
        assert.deepEqual(first,{...version,callID,seq:1,data:full});
        assert.deepEqual(await pull(i,0),first);
        for (let after=1;after<8;after++) assert.equal((await pull(i,after)).seq,after+1);
    }
    const wait=pull(0,8);
    assert.equal(s.activity().pulls,1);
    await assert.rejects(pull(0,8),{status:409});
    await push(1,9,'Ag==');
    assert.equal((await wait).data,'Ag==');
    const final=pull(0,9);
    assert.equal((await push(1,9,'Ag==')).acceptedThrough,9);
    assert.equal(s.activity().pulls,1);
    await s.submit(1,'hangup',{callID,action:'cancel'});
    await assert.rejects(final,{status:409});
    assert.equal(s.activity().queuedBytes,0);
    assert.equal(s.activity().pulls,0);
    await s.pair();
    await assert.rejects(push(0,10,full),{status:409});
    await assert.rejects(pull(1,0),{status:409});
});

test('opposite slots share a pending room open and receive distinct credentials', async t=>{
    const entered=Promise.withResolvers(), release=Promise.withResolvers();
    const opened=[], issued=[];
    const s=await service(t,{media:fakeMedia({
        async open(id) { opened.push(id); entered.resolve(); await release.promise; },
        async issue(id,participant) {
            issued.push([id,participant]);
            return {...fakeGrant,token:randomID()};
        },
    })});
    await s.both();
    const callID=await s.pair();
    const {descriptor}=await s.submit(0,'state');
    const left=s.token(0,callID);
    await entered.promise;
    const right=s.token(1,callID);
    try {
        assert.equal(s.activity().issuing,2);
        assert.deepEqual(issued,[]);
        assert.deepEqual(opened,[callID]);
    } finally { release.resolve(); }
    const [a,b]=await Promise.all([left,right]);
    assert.deepEqual(opened,[callID]);
    assert.deepEqual(issued,[[callID,descriptor.participant1],[callID,descriptor.participant2]]);
    assert.notEqual(a.token,b.token);
    assert.notEqual(a.presenceID,b.presenceID);
    assert.equal(a.room,b.room);
});

test('token issuance has one reservation per slot, and End interrupts both provider waits', async t => {
    for (const stage of ['open','issue']) {
        const entered = Promise.withResolvers(), release = Promise.withResolvers();
        let opened = 0, issued = 0, deleted = 0;
        const block=async name=>{
            if (stage===name) { entered.resolve(); await release.promise; }
        };
        const s = await service(t,{media:{
            async open() { opened++; await block('open'); },
            async issue() { issued++; await block('issue'); return {url:'ws://127.0.0.1:7880',token:'synthetic'}; },
            async end() { deleted++; return {room:'confirmed',removals:[]}; },
        }});
        await s.both();
        const callID=await s.pair(), requestID=randomUUID();
        const waiting=assert.rejects(s.token(1,callID,requestID),{status:409});
        await entered.promise;
        await assert.rejects(s.token(1,callID),{status:409});
        await assert.rejects(s.token(0,callID,requestID),{status:409});
        const pending=s.submit(0,'relayPull',{callID,after:0});
        const ending=s.submit(1,'hangup',{callID,action:'hangup'});
        assert.equal(s.diagnosticState().granted,false);
        await assert.rejects(pending,{status:409});
        const next=await s.submit(0,'call');
        release.resolve();
        await waiting;
        assert.equal((await ending).ended,true);
        assert.deepEqual(await s.submit(0,'state'),next);
        assert.equal(opened,1);
        assert.equal(issued,stage==='issue' ? 1 : 0);
        assert.equal(deleted,1);
    }
});

test('managed overrides cannot silently select a default enrollment or the wrong service ports', () => {
    const control = {SC_CONTROL:'/private/tmp/library'};
    const fixture = {...control,SC_SERVICE_DIR:'/private/tmp/library/simulator',SC_PORTS:'18787,17880,17882'};
    for (const profile of ['default','iphone17']) {
        const terminal = {SC_SIMULATOR_PROFILE:profile};
        assert.deepEqual(servicePorts(terminal,false),[8787,7880,7882]);
        assert.deepEqual(servicePorts({...control,...terminal},false),[8787,7880,7882]);
    }
    assert.deepEqual(servicePorts(fixture,false),[18787,17880,17882]);
    assert.deepEqual(servicePorts({...fixture,SC_PORTS:'1024,65535,65534'},false),[1024,65535,65534]);
    assert.deepEqual(servicePorts({},true),[8788,7880,7882]);
    for (const patch of [{SC_CONTROL:undefined},{SC_SERVICE_DIR:undefined},{SC_SERVICE_DIR:''},
        {SC_SERVICE_DIR:'relative'},{SC_PORTS:undefined},{SC_SIMULATOR_PROFILE:'iphone17'}]) {
        assert.throws(()=>servicePorts({...fixture,...patch},false));
    }
    for (const ports of ['8787,17880,17882','1023,1100,1101','65536,1100,1101','1099,1100,1100',
        '01099,1100,1101','1099, 1100,1101','1099,1100','1099,1100,1101,1102','1.1e4,1100,1101']) {
        assert.throws(()=>servicePorts({...fixture,SC_PORTS:ports},false));
    }
});

test('separate relay budget and explicit simulator origins, with no cleartext phone fallback',async t=>{
    const {phoneAdmission}=await import('./phone-policy.mjs');
    const admit=phoneAdmission();
    for(let i=0;i<80;i++) assert.equal(admit(i%2?'/relayPush':'/relayPull','shared','John'),true);
    assert.equal(admit('/relayPush','shared','John'),false);
    for (const route of ['/approve','/presence','/changes','/state','/hangup']) assert.equal(admit(route,'shared','John'),true);
    assert.equal(admit('/relayPush','shared','Mark'),true);
    const selection={approval:'http://localhost:49120',media:'ws://localhost:49220'};
    const s=await service(t,{profile:selection});
    selection.approval='http://127.0.0.1:19999';
    const row=await s.submit(0,'directory');
    assert.equal(row.approvalOrigin,'http://127.0.0.1:49120');
    assert.equal(row.mediaOrigin,'ws://127.0.0.1:49220');
    for(const approval of ['http://127.0.0.1:1','http://127.0.0.1:9876/','https://approval.invalid',
        'http://127.0.0.1','http://localhost:65536','http://127.0.0.2:8787']) {
        assert.throws(()=>createService({directory:s.directory,profile:{...selection,approval}}));
    }
    assert.throws(()=>createService({directory:s.directory,tls:{},profile:selection}));
});

test('v2 evidence separates app, service and common events without widening v1', async () => {
    const {parse}=await import('../scripts/diagnostics.mjs');
    const base={v:2,source:'A',run:randomID(),epoch:randomID(),wall:1900000000000,ms:1,seq:1};
    const call=randomID().slice(0,24);
    const event={...base,kind:'recordVerification',op:1,call,reason:'success',slot:1};
    for (const [kind,reason,fields] of [
        ['approvalSubmission','submitted',{}],['authorityResult','confirmed',{}],
        ['recordVerification','success',{slot:2}],['handshake','started',{}],['handshake','confirmed',{}],
        ['bilateralAccept','success',{}],['attemptCanceled','expired',{deadline:1800000010000}],
        ['audioOff','confirmed',{mic:false,live:false,running:false}],
    ]) {
        const e={...base,kind,reason,op:1,call,...fields};
        assert.equal(valid(e),true,kind);
        for (const changed of [{v:1},{v:3},{source:'N'},{kind:'unknownKind'},{secret:'private'},
            {call:randomUUID()},{op:0},{reason:'storage'},{req:call},{packets:17}])
            assert.equal(valid({...e,...changed}),false,kind);
    }
    const relay={...base,source:'N',kind:'relay',op:1,call,route:'relayPush',slot:2,
        link:'missing',reason:'queued',bytes:8192,count:65536};
    assert.equal(valid(relay),true);
    for (const changed of [{v:1},{source:'B'},{count:65537},{bytes:8193},{bytes:0},{slot:0},
        {route:'state'},{route:'relayPull'},{link:'linked'},{data:'AA=='},{reason:'idle'},{challenge:call}])
        assert.equal(valid({...relay,...changed}),false);
    for (const changed of [{slot:undefined},{slot:3},{kind:'audioOff',reason:'confirmed',mic:true}])
        assert.equal(valid({...event,...changed}),false);
    for (const source of ['A','B','N']) {
        for (const v of [1,2]) assert.equal(valid({...base,v,source,kind:'marker',mark:1}),true);
        const expired={...base,source,call,kind:source==='N'?'revoked':'applied',termination:'invitationExpired'};
        assert.equal(valid(expired),true);
        assert.equal(valid({...expired,v:1}),false);
        assert.equal(valid({...expired,v:1,termination:'approvalExpired'}),true);
    }
    for (const route of ['register','directory']) assert.equal(valid({...base,kind:'send',req:call,route}),false);
    assert.equal(valid({...base,v:1,kind:'send',req:call,route:'register'}),true);
    assert.equal(valid({...base,v:1,kind:'send',req:call,route:'relayPull'}),false);
    const old={...base,v:1,seq:2,kind:'marker',mark:1};
    assert.throws(()=>parse([event,old].map(e=>JSON.stringify(e)+'\n').join(''),[]));
});


function rawPost(s,path,body,streamed=false,headers={}) {
    return new Promise((resolve,reject)=>{
        const req=httpRequest({host:'127.0.0.1',port:s.server.address().port,path:'/'+path,method:'POST',
            agent:false,headers:{authorization:s.auth(0),'content-type':'application/json; charset=UTF-8',
                ...(streamed?{'transfer-encoding':'chunked'}:{'content-length':body.length}),...headers}},res=>{
            const parts=[];
            res.on('data',part=>parts.push(part));
            res.once('error',reject);
            res.once('end',()=>resolve({status:res.statusCode,headers:res.headers,bytes:Buffer.concat(parts)}));
        });
        req.once('error',reject);
        if (!streamed) return req.end(body);
        req.write(body.subarray(0,3));
        req.write(body.subarray(3,body.length-1));
        req.end(body.subarray(-1));
    });
}

for (const record of [false,true]) test(`framed and streamed HTTP limit, strict JSON and upgrade behavior, capture=${record}`,async t=>{
    const s=await service(t,{record});
    await s.both();
    await s.listen();
    const json=JSON.stringify(version);
    for (const streamed of [false,true]) {
        for (const n of [16383,16384,16385]) {
            const response=await rawPost(s,'state',Buffer.from(json.padEnd(n)),streamed);
            assert.equal(response.status,n===16385?413:200);
            assert.equal(response.headers['cache-control'],'no-store');
            assert.ok(response.bytes.length<=16384 && !response.headers.location && !response.headers['content-encoding']);
            assert.equal(JSON.parse(response.bytes).protocol,'sc3');
        }
        for (const malformed of [
            Buffer.concat([encode(version),Buffer.of(255)]),Buffer.from([239,187,191,...encode(version)]),
            '[]','null','{}{}',json+' trailing','{"protocol":"sc3","protocol":"sc3","suite":"0002"}',
            '{"protocol":"sc3","\\u0070rotocol":"sc3","suite":"0002"}',
            ...['"extra":0','"__proto__":1','"slot":-0','"slot":1.0','"slot":1e0','"slot":1E-3','"slot":01',
                '"slot":9007199254740992','"slot":null','"slot":false','"slot":{}','"slot":"\\ud800"']
                .map(field=>json.slice(0,-1)+','+field+'}'),
        ]) assert.equal((await rawPost(s,'call',Buffer.from(malformed),streamed)).status,400);
        for (const headers of [{'content-encoding':'gzip'},{'content-encoding':'deflate'},
            {'content-type':'text/plain'},{'content-type':'application/json;charset=utf-16'}])
            assert.equal((await rawPost(s,'call',encode(version),streamed,headers)).status,400);
    }
    for (const route of ['call','state','token','approve','challenge','approvalRecord','relayPull','relayPush']) {
        for (const obsolete of [{},{...version,suite:'0001'},{protocol:'sc3'}]) {
            const response=await rawPost(s,route,encode(obsolete));
            assert.equal(response.status,409);
            assert.deepEqual(JSON.parse(response.bytes),{...version,error:'Audio protocol upgrade required'});
        }
        assert.equal((await s.post(null,route)).status,401);
        assert.equal((await s.post(1,route,{}, {headers:{authorization:'Bearer '+randomID()}})).status,401);
    }
    assert.equal((await rawPost(s,'call',encode(version),false,{authorization:[s.auth(0),s.auth(1)]})).status,400);
    assert.equal((await s.submit(0,'state')).callID,undefined);
    const created=await rawPost(s,'call',Buffer.from('{"\\u0070rotocol":"sc3","suite":"0002"}'));
    assert.equal(created.status,200);
    const {callID}=JSON.parse(created.bytes);
    const {status}=await rawPost(s,'hangup',encode({callID,action:'cancel'}));
    assert.equal(status,200);
    if (record) assert.ok(await s.diagnostics.close());
});

test('one-use challenges, canonical proof fields, signature roles and a fresh paired window',async t=>{
    let now=1800000000000;
    const s=await service(t,{now:()=>now});
    await s.both();
    const {callID}=await s.submit(0,'call');
    const identity=s.keys[0].signing.publicKey.export({type:'spki',format:'der'}).toString('base64');
    const spki=newSPKI();
    const wrong=Buffer.from(spki,'base64');
    wrong[16]^=1;
    for (const bad of [identity,'',spki+'=',spki.slice(0,-1),spki.slice(0,-1)+' ',wrong.toString('base64')])
        await assert.rejects(s.challenge(0,callID,bad),{status:400});
    const original=await s.challenge(0,callID,spki);
    await assert.rejects(s.challenge(1,callID,spki),{status:409});
    const replacement=await s.challenge(0,callID);
    await assert.rejects(s.submit(0,'approve',s.signed(0,original)),{status:403});
    await assert.rejects(s.submit(1,'approve',s.signed(0,replacement)),{status:403});
    const mutations=[
        {mlDsaSignature:'AA=='},{mlDsaSignature:Buffer.alloc(3308).toString('base64')},
        {mlDsaSignature:Buffer.alloc(3310).toString('base64')},{ecdsaSignature:''},
        {ecdsaSignature:Buffer.from('300602010102010100','hex').toString('base64')},
        {ecdsaSignature:Buffer.from('3006020180020101','hex').toString('base64')},
        {ecdsaSignature:Buffer.from('300702020001020101','hex').toString('base64')},
        {ecdsaSignature:'MAI='},
    ];
    let current=replacement;
    for (const mutation of mutations) {
        const body=s.signed(0,current);
        await assert.rejects(s.submit(0,'approve',{...body,...mutation}),{status:400});
        await assert.rejects(s.submit(0,'approve',body),{status:403,message:'Replay rejected'});
        assert.deepEqual((await s.submit(1,'state')).acceptedSlots,[]);
        current=await s.challenge(0,callID);
    }
    now+=59000;
    const body=s.signed(0,current);
    delete body.ecdsaSignature;
    const [success,duplicate]=await Promise.allSettled([s.submit(0,'approve',body),s.submit(0,'approve',body)]);
    assert.equal(success.value.results.John.ecdsa,'unavailable');
    assert.equal(duplicate.reason.status,403);
    const saved=await s.submit(1,'approvalRecord',{callID,slot:1});
    now+=59000;
    assert.ok(now>current.expires);
    assert.equal((await s.submit(0,'state')).approvalRemainingMs,1000);
    const paired=await s.approve(1,callID);
    assert.equal(paired.audioLeaseRemainingMs,35000);
    assert.deepEqual(await s.submit(0,'approvalRecord',{callID,slot:1}),saved);
    await assert.rejects(s.challenge(1,callID),{status:409});
    await assert.rejects(s.submit(0,'approve',body),{status:403});
});

test('unanswered invitation expires autonomously after two minutes even with fresh challenges',async t=>{
    t.mock.timers.enable({apis:['setTimeout']});
    let now=1800000000000;
    const s=await service(t,{now:()=>now});
    const tick=ms=>{ now+=ms; t.mock.timers.tick(ms); };
    await s.both();
    for (const issued of [false,true]) {
        const {callID}=await s.submit(0,'call');
        if (issued) await s.challenge(1,callID);
        tick(60000);
        assert.ok(s.diagnosticState().running);
        tick(59999);
        await assert.rejects(s.submit(1,'call'),{status:409});
        const pending=issued && await s.challenge(0,callID);
        if (pending) assert.equal(pending.expires,now+60000);
        assert.equal((await s.submit(0,'state',{callID})).approvalRemainingMs,undefined);
        tick(1);
        assert.deepEqual(s.diagnosticState(),{running:false,count:0,granted:false});
        const expired=await s.submit(1,'state',{callID});
        assert.deepEqual(expired.termination,{reason:'invitationExpired'});
        assert.ok(expired.ended && !expired.roomAccess && !expired.descriptor && !expired.audioLeaseRemainingMs);
        if (pending) await assert.rejects(s.submit(0,'approve',s.signed(0,pending)),{status:409});
        await assert.rejects(s.challenge(1,callID),{status:409});
        const fresh=await s.submit(1,'call');
        assert.notEqual(fresh.callID,callID);
        tick(60000);
        await assert.rejects(s.submit(0,'hangup',{callID}),{status:409});
        assert.ok(s.diagnosticState().running);
        await s.submit(1,'hangup',{callID:fresh.callID,action:'cancel'});
    }
});

test('late approval and new calls enforce invitation expiry before a delayed timer fires',async t=>{
    let now=1800000000000;
    const s=await service(t,{now:()=>now});
    await s.both();
    const {callID}=await s.submit(0,'call');
    now+=119999;
    const signed=s.signed(1,await s.challenge(1,callID));
    now++;
    await assert.rejects(s.submit(1,'approve',signed),{status:409});
    assert.deepEqual((await s.submit(0,'state')).termination,{reason:'invitationExpired'});
    const next=await s.submit(1,'call');
    now+=3*60*60*1000;
    const fresh=await s.submit(0,'call');
    assert.notEqual(fresh.callID,next.callID);
    await assert.rejects(s.submit(1,'approve',signed),{status:409});
    assert.deepEqual(await s.submit(0,'state'),fresh);
});

test('invitation timeout wakes the waiting installation and records exactly one revocation',async t=>{
    t.mock.timers.enable({apis:['setTimeout']});
    let now=1800000000000;
    const s=await service(t,{record:true,now:()=>now});
    await s.both();
    const origin=await s.listen();
    const initial=await s.post(0,'call');
    const {callID}=await initial.json();
    now+=119999;
    t.mock.timers.tick(119999);
    const watch=fetch(origin+'/changes',{method:'POST',headers:{
        authorization:s.auth(1),'x-sc-version':initial.headers.get('x-sc-version')
    },signal:AbortSignal.timeout(3000)});
    await observe(()=>s.activity().watchers===1);
    now++;
    t.mock.timers.tick(1);
    assert.equal(s.activity().watchers,0);
    const wake=await watch;
    assert.equal(wake.status,204);
    assert.equal(wake.headers.get('x-sc-wake'),'change');
    const ended=await s.post(1,'state',{callID});
    assert.notEqual(ended.headers.get('x-sc-version'),initial.headers.get('x-sc-version'));
    assert.deepEqual((await ended.json()).termination,{reason:'invitationExpired'});
    assert.equal((await s.post(1,'call')).status,200);
    assert.ok(await s.diagnostics.close());
    const events=readFileSync(s.diagnostics.file,'utf8').trim().split('\n').map(JSON.parse);
    assert.ok(events.every(valid));
    assert.deepEqual(events.filter(e=>e.kind==='revoked').map(e=>e.termination),['invitationExpired']);
});

for (const offset of [-1,0,1]) {
    test(`invitation boundary during first signature verification, offset ${offset}`,async t=>{
        let now=1800000000000;
        const s=await service(t,{now:()=>now});
        await s.both();
        const {callID}=await s.submit(1,'call');
        const deadline=now+120000;
        now=deadline-2;
        const signed=s.signed(0,await s.challenge(0,callID));
        const timings=[];
        timings.push=item=>{
            if (item.startsWith('ecdsa;')) now=deadline+offset;
            return Array.prototype.push.call(timings,item);
        };
        const decision=s.submit(0,'approve',signed,timings);
        if (offset<0) {
            assert.equal((await decision).approvalRemainingMs,60000);
            now=deadline;
            assert.equal((await s.submit(1,'state')).approvalRemainingMs,59999);
            now+=59998;
            assert.equal((await s.approve(1,callID)).audioLeaseRemainingMs,35000);
        } else {
            await assert.rejects(decision,{status:409});
            assert.deepEqual((await s.submit(1,'state')).termination,{reason:'invitationExpired'});
            await assert.rejects(s.submit(1,'approvalRecord',{callID,slot:1}),{status:409});
        }
        assert.equal(timings.length,2);
    });
}

test('pending expiry stays lazy until an authenticated control request',async t=>{
    t.mock.timers.enable({apis:['setTimeout']});
    let now=1800000000000;
    const s=await service(t,{now:()=>now});
    await s.both();
    const {callID}=await s.submit(1,'call');
    await s.approve(0,callID);
    now+=59999;
    t.mock.timers.tick(59999);
    assert.ok(s.diagnosticState().running);
    now++;
    t.mock.timers.tick(1);
    // The timer invalidates the watcher. An untrusted request or calibration
    // must not perform lazy expiry, nor can any later approval take effect.
    await assert.rejects(s.handle('/state',version),{status:401});
    await assert.rejects(s.handle('/calibrate',{}),{status:404});
    assert.equal(s.diagnosticState().running,true);
    assert.equal((await s.submit(1,'state',{callID})).termination.reason,'approvalExpired');
    assert.equal(s.diagnosticState().running,false);
});

test('relay idle, repeated bytes, stale cursor, timeout and lease revocation share one call owner',async t=>{
    t.mock.timers.enable({apis:['setTimeout']});
    let now=1800000000000;
    const s=await service(t,{now:()=>now});
    await s.both();
    const callID=await s.pair();
    const pull=after=>s.submit(0,'relayPull',{callID,after});
    const push=(seq,data='Aw==')=>s.submit(1,'relayPush',{callID,seq,data});
    for (const n of [-1,1.1,0x100000000,'1']) {
        await assert.rejects(pull(n),{status:400});
        await assert.rejects(push(n),{status:400});
    }
    for (const data of ['','Aw','Ax==','Aw===','Aw==\n','____',Buffer.alloc(8193).toString('base64')])
        await assert.rejects(push(1,data),{status:400});
    await assert.rejects(push(0xffffffff),{status:409});
    await assert.rejects(pull(0xffffffff),{status:409});
    const idle=pull(0);
    now+=5999;
    t.mock.timers.tick(5999);
    assert.equal(s.activity().pulls,1);
    now++;
    t.mock.timers.tick(1);
    assert.deepEqual(await idle,{...version,callID,idle:true});
    await push(1);
    await push(2);
    assert.equal((await pull(0)).seq,1);
    await assert.rejects(pull(2),{status:409});
    assert.equal((await pull(1)).seq,2);
    await assert.rejects(pull(0),{status:409});
    assert.equal((await pull(1)).seq,2);
    now+=28999;
    const waiting=assert.rejects(pull(2),{status:409});
    now++;
    // This same noncanonical chunk returned 400 while live. Expiry wins
    // before allocating a decoded buffer and must release the pending pull.
    await assert.rejects(push(3,'Ax=='),{status:409});
    await waiting;
    await assert.rejects(push(3),{status:409});
    assert.equal((await s.submit(1,'state')).termination.reason,'reconnectExpired');
    assert.equal(s.activity().queuedBytes,0);
});

async function observe(predicate) {
    const deadline = performance.now()+3000;
    while (!predicate()) {
        assert.ok(performance.now()<deadline,'Expected service activity was never reached');
        await new Promise(resolve=>setImmediate(resolve));
    }
}
const fakeGrant={url:'ws://127.0.0.1:7880',token:'temporary-fixture'};
const requestToken=callID=>({callID,requestID:randomUUID(),presence:'v1',recovery:'v1',audioLease:'v2'});
const fakeMedia=(overrides={})=>({open:async()=>{},issue:async()=>fakeGrant,end:async()=>({room:'confirmed'}),...overrides});

test('v2 links real decisions, records and relay only to the authenticated request in that run',async t=>{
    const s=await service(t,{record:true});
    await s.both();
    await s.listen();
    const {callID}=await s.submit(0,'call');
    const {run,call}=s.diagnostics;
    const app=[];
    const epochs=[randomID(),randomID()];
    async function exchange(i,route,fields) {
        const nonce=randomID(),source=i===0?'A':'B';
        app.push({v:2,run,source,epoch:epochs[i],wall:Date.now(),ms:1,seq:app.length+1,kind:'send',
            route,call:call(callID),req:call(nonce)});
        const result=await s.post(i,route,{...fields,callID},{headers:{'x-sc-observation':run+'.'+source+'.'+nonce}});
        assert.equal(result.status,200);
        return result.json();
    }
    await exchange(0,'approve',s.signed(0,await s.challenge(0,callID)));
    await exchange(1,'approvalRecord',{slot:1});
    await s.approve(1,callID);
    const data=randomBytes(512).toString('base64');
    await exchange(1,'relayPush',{seq:1,data});
    assert.equal((await exchange(0,'relayPull',{after:0})).data,data);
    assert.ok(await s.diagnostics.close());
    const lines=readFileSync(s.diagnostics.file,'utf8');
    assert.ok(!lines.includes(data) && !lines.includes(callID));
    const events=[...app,...lines.trim().split('\n').map(JSON.parse)];
    assert.ok(events.every(valid));
    const observed=exchanges(events);
    assert.equal(observed.length,4);
    for (const {group,linked} of observed) {
        assert.equal(linked,true);
        const auth=group.find(e=>e.kind==='auth');
        const effect=group.find(e=>['approved','relay','recordServed'].includes(e.kind));
        assert.ok(effect && auth);
        const change=(event,fields)=>group.map(e=>e===event?{...e,...fields}:e);
        const invalid=[group.filter(e=>e!==auth),[...group,auth],change(auth,{seq:effect.seq+1}),
            change(auth,{run:randomID()}),change(auth,{v:1}),change(effect,{call:randomID().slice(0,24)}),
            change(group.find(e=>e.kind==='send'),{call:undefined})];
        if (effect.kind==='approved') {
            const consumed=group.find(e=>e.kind==='consumed');
            invalid.push(group.filter(e=>e!==consumed),[...group,consumed],change(consumed,{seq:effect.seq+1}));
        } else invalid.push(change(auth,{slot:3-effect.slot}));
        for (const [index,rows] of invalid.entries())
            assert.equal(exchanges(rows)[0].linked,false,effect.route+' mutation '+index);
    }
});

test('two simultaneous approvals are ordered once in the captured service',async t=>{
    const acceptedAt=Date.now();
    const s=await service(t,{record:true,now:()=>acceptedAt});
    await s.both();
    await s.listen();
    const {callID}=await (await s.post(0,'call')).json();
    const signed=await Promise.all([0,1].map(async i=>{
        const challenge=await (await s.post(i,'challenge',{callID,spki:newSPKI()})).json();
        return s.signed(i,challenge);
    }));
    const responses=await Promise.all([0,1,0,1].map(i=>s.post(i,'approve',signed[i])));
    assert.deepEqual(responses.map(r=>r.status).sort(),[200,200,403,403]);
    const views=await Promise.all(responses.filter(r=>r.ok).map(r=>r.json()));
    assert.deepEqual(views.map(v=>v.acceptedSlots.length).sort(),[1,2]);
    assert.equal(views.filter(v=>v.roomAccess).length,1);
    assert.equal((await s.post(1,'hangup',{callID})).status,200);
    assert.ok(await s.diagnostics.close());
    const events=readFileSync(s.diagnostics.file,'utf8').trim().split('\n').map(JSON.parse);
    const effects=events.filter(e=>e.kind==='approved');
    assert.equal(effects.length,2);
    assert.equal(effects.filter(e=>e.granted).length,1);
    for (const effect of effects) {
        const window=effect.granted ? 35000 : 60000;
        assert.equal(effect.deadline,acceptedAt+window);
        assert.equal(effect.durationMs,window);
        const selected=events.filter(e=>e.op===effect.op);
        assert.deepEqual(selected.map(e=>e.kind),['receipt','auth','consumed','decision','verification','verification',
            'approved','snapshot','reply','finish']);
    }
    assert.equal(events.filter(e=>e.kind==='consumed').length,2);
    assert.equal(events.filter(e=>e.kind==='reject' && e.reason==='replay').length,2);
});

test('half-open relay pull keeps its reader, distinguishes conflicts and preserves an unacknowledged chunk', async t=>{
    const s=await service(t);
    await s.both();
    const origin=await s.listen(), callID=await s.pair();
    const body={callID,after:0}, route='relayPull';
    // Lose only the client leg. The server still owns the original pull.
    const upstream=Promise.withResolvers();
    const proxy=createServer(req=>{
        const forwarded=httpRequest(origin+'/'+route,{method:'POST',headers:req.headers},reply=>{
            const chunks=[];
            reply.on('data',chunk=>chunks.push(chunk));
            reply.once('end',()=>upstream.resolve(Buffer.concat(chunks)));
        });
        forwarded.on('error',upstream.resolve);
        req.pipe(forwarded);
    });
    t.after(()=>{ proxy.closeAllConnections(); proxy.close(); });
    proxy.listen(0,'127.0.0.1');
    await once(proxy,'listening');
    const client=new AbortController();
    const lost=assert.rejects(fetch('http://127.0.0.1:'+proxy.address().port+'/'+route,{
        method:'POST',signal:client.signal,body:encode({...version,...body}),
        headers:{authorization:s.auth(1),'content-type':'application/json'},
    }),{name:'AbortError'});
    await observe(()=>s.activity().pulls===1);
    client.abort();
    await lost;
    const overlaps=await Promise.all(Array.from({length:4},()=>s.post(1,route,body)));
    for (const response of overlaps) {
        assert.equal(response.status,409);
        assert.equal(response.headers.get('retry-after'),'1');
        assert.equal(response.headers.get('cache-control'),'no-store');
        const data=await response.bytes();
        assert.equal(response.headers.get('content-length'),String(data.length));
        assert.equal(response.headers.get('transfer-encoding'),null);
        assert.deepEqual(JSON.parse(Buffer.from(data)),{...version,...body,code:'RELAY_PULL_PENDING'});
    }
    assert.equal(s.activity().pulls,1);
    for (const [i,change,status] of [[null,{},401],[1,{callID:randomUUID()},409],[1,{after:1},409]]) {
        const rejected=await s.post(i,route,{...body,...change});
        assert.equal(rejected.status,status);
        assert.equal(rejected.headers.get('retry-after'),null);
        assert.equal((await rejected.json()).code,undefined);
    }
    const unknown=await s.post(1,route,body,{headers:{authorization:'Bearer '+randomID()}});
    assert.equal(unknown.status,401);
    assert.equal((await unknown.json()).code,undefined);
    // The other authenticated participant has an independent direction,
    // even with a byte-identical request and the same cursor.
    const reverse=s.post(0,route,body);
    await observe(()=>s.activity().pulls===2);
    const opposite={callID,seq:1,data:'AQ=='};
    await s.submit(1,'relayPush',opposite);
    assert.deepEqual(await (await reverse).json(),{...version,...opposite});
    assert.equal(s.activity().pulls,1);
    const first={callID,seq:1,data:'Ag=='};
    await s.submit(0,'relayPush',first);
    const repeated=await (await s.post(1,route,body)).json();
    assert.deepEqual(repeated,{...version,...first});
    const next=s.post(1,route,{callID,after:1});
    await observe(()=>s.activity().pulls===1);
    // A late response to the original cursor cannot consume the next chunk.
    assert.deepEqual(JSON.parse(await upstream.promise),repeated);
    const stale=await s.post(1,route,body);
    assert.equal(stale.status,409);
    assert.equal((await stale.json()).error,'Relay cursor conflict');
    await s.submit(0,'relayPush',{callID,seq:2,data:'Aw=='});
    assert.deepEqual(await (await next).json(),{...version,callID,seq:2,data:'Aw=='});
});

test('pending retries never reset six seconds, renew either lease or survive End or replacement', async t=>{
    t.mock.timers.enable({apis:['setTimeout']});
    let now=1800000000000;
    const tick=ms=>{ now+=ms; t.mock.timers.tick(ms); };
    const s=await service(t,{now:()=>now});
    await s.both();
    const callID=await s.pair();
    const pull=(after=0)=>s.submit(0,'relayPull',{callID,after});
    const original=pull().catch(error=>error);
    for (const ms of [120,220,420,840,1000,1000,1000,1399]) {
        tick(ms);
        await assert.rejects(pull(),{status:409,code:'RELAY_PULL_PENDING'});
        await assert.rejects(pull(1),{status:409,message:'Relay cursor conflict'});
        assert.equal(s.activity().pulls,1);
    }
    tick(1);
    assert.deepEqual(await original,{...version,callID,idle:true});
    assert.equal((await s.submit(0,'state')).audioLeaseRemainingMs,29000);
    const waiting=assert.rejects(pull(),{status:409,message:'Call is no longer active'});
    const send=s.submit(1,'relayPush',{callID,seq:1,data:'Ag=='});
    const end=s.submit(1,'hangup',{callID,action:'cancel'});
    const fresh=s.submit(1,'call');
    await Promise.all([waiting,send,end]);
    assert.notEqual((await fresh).callID,callID);
    await assert.rejects(pull(),{status:409,message:'Call is no longer active'});
    assert.equal(s.activity().queuedBytes,0);
    assert.equal(s.activity().pulls,0);
});

test('expiry between admission and the HTTP reply suppresses the pending hint',async t=>{
    let now=1800000000000, expireAfterAdmission=false;
    const s=await service(t,{now:()=>{
        if (expireAfterAdmission) {
            expireAfterAdmission=false;
            queueMicrotask(()=>now++);
        }
        return now;
    }});
    await s.both();
    await s.listen();
    const callID=await s.pair(), request={callID,after:0};
    const held=s.post(1,'relayPull',request);
    await observe(()=>s.activity().pulls===1);
    now+=34999;
    expireAfterAdmission=true;
    const retry=await s.post(1,'relayPull',request);
    for (const response of [retry,await held]) {
        assert.equal(response.status,409);
        assert.equal(response.headers.get('retry-after'),null);
        assert.deepEqual(await response.json(),{...version,error:'Call is no longer active'});
    }
    assert.equal((await s.submit(0,'state')).termination.reason,'reconnectExpired');
    assert.equal(s.activity().pulls,0);
});

test('overlap consumes the relay quota but cannot delay hangup or send bytes after expiry',async t=>{
    let now=1800000000000;
    const s=await service(t,{now:()=>now});
    await s.both();
    await s.listen();
    const callID=await s.pair(), request={callID,after:0};
    const held=s.post(1,'relayPull',request);
    await observe(()=>s.activity().pulls===1);
    for (let i=1;i<80;i++) {
        const pending=await s.post(1,'relayPull',request);
        assert.equal(pending.status,409);
        assert.equal((await pending.json()).code,'RELAY_PULL_PENDING');
    }
    const denied=await s.post(1,'relayPull',request);
    assert.equal(denied.status,429);
    assert.equal(denied.headers.get('retry-after'),'10');
    assert.equal((await s.post(1,'hangup',{callID})).status,200);
    const closed=await held;
    assert.equal(closed.status,409);
    assert.equal((await closed.json()).code,undefined);

    const next=await s.pair();
    const late=assert.rejects(s.submit(0,'relayPull',{callID:next,after:0}),{status:409,message:'Call is no longer active'});
    now+=34999;
    await assert.rejects(s.submit(0,'relayPull',{callID:next,after:0}),{code:'RELAY_PULL_PENDING'});
    const write=s.submit(1,'relayPush',{callID:next,seq:1,data:'AQ=='});
    now++;
    await Promise.all([late,write]);
    assert.equal(s.activity().queuedBytes,0);
    assert.equal((await s.submit(1,'state')).termination.reason,'reconnectExpired');
});

test('aborted HTTP pull frees its lane, retries deliver unchanged, traffic cannot starve control',async t=>{
    const s=await service(t,{record:true});
    await s.both();
    await s.listen();
    const callID=await s.pair();
    const controller=new AbortController();
    const stopped=assert.rejects(s.post(1,'relayPull',{callID,after:0},{signal:controller.signal}),{name:'AbortError'});
    await observe(()=>s.activity().pulls===1);
    controller.abort();
    await stopped;
    await observe(()=>s.activity().pulls===0);
    const waiting=s.post(1,'relayPull',{callID,after:0});
    await observe(()=>s.activity().pulls===1);
    const chunk={callID,seq:1,data:Buffer.alloc(8192,255).toString('base64')};
    assert.equal(chunk.data.length,10924);
    const escaped=JSON.stringify({...version,...chunk}).replaceAll('/','\\/');
    assert.equal((await rawPost(s,'relayPush',Buffer.from(escaped),true)).status,413);
    assert.equal(s.activity().pulls,1);
    for (let i=0;i<79;i++) {
        const reply=await s.post(0,'relayPush',chunk);
        assert.equal(reply.status,200);
        await reply.body.cancel();
    }
    const limited=await s.post(0,'relayPush',chunk);
    assert.equal(limited.status,429);
    assert.equal(limited.headers.get('retry-after'),'10');
    assert.deepEqual(await (await waiting).json(),{...version,...chunk});
    const control=await s.post(0,'state',{callID});
    assert.equal(control.status,200);
    const watching=fetch('http://127.0.0.1:'+s.server.address().port+'/changes',{method:'POST',
        headers:{authorization:s.auth(1),'x-sc-version':control.headers.get('x-sc-version')},signal:AbortSignal.timeout(3000)});
    const pull=s.post(1,'relayPull',{callID,after:1});
    await observe(()=>s.activity().pulls===1 && s.activity().watchers===1);
    assert.equal((await s.post(0,'hangup',{callID})).status,200);
    assert.equal((await watching).status,204);
    assert.equal((await pull).status,409);
    assert.equal(s.activity().queuedBytes,0);
    assert.ok(await s.diagnostics.close());
});

test('session reads require both live presence requests before initial media admission', async t => {
    const s=await service(t,{media:fakeMedia()});
    await s.both();
    const base=await s.listen();
    const callID=await s.pair();
    const tokens=await Promise.all([s.token(0,callID),s.token(1,callID)]);
    const read=(i,session=tokens[i].presenceID)=>s.submit(i,'state',{callID,audioSession:session});
    const listen=(i,signal)=>fetch(base+'/presence',{method:'POST',
        headers:{authorization:s.auth(i),'x-sc-presence':tokens[i].presenceID},signal});
    const initial=await read(0);
    const renew=i=>s.submit(i,'state',{callID,audioSession:tokens[i].presenceID,audioCall:callID});
    assert.equal((await renew(0)).audioLeaseRenewed,false,'a token is not a listener');
    assert.equal(initial.audioSessionCurrent,true);
    assert.equal(initial.audioPresenceReady,false);
    assert.equal(initial.missingAudio,undefined);
    assert.equal((await s.submit(0,'state',{callID})).audioPresenceReady,undefined);
    const first=listen(0,AbortSignal.timeout(5000));
    await observe(()=>s.activity().presence===1);
    assert.equal((await read(0)).audioPresenceReady,false);
    assert.equal((await renew(0)).audioLeaseRenewed,false,'one listener');
    const before=await s.post(0,'state',{callID,audioSession:tokens[0].presenceID});
    await before.body.cancel();
    const watch=fetch(base+'/changes',{method:'POST',
        headers:{authorization:s.auth(0),'x-sc-version':before.headers.get('x-sc-version')},
        signal:AbortSignal.timeout(4000)});
    await observe(()=>s.activity().watchers===1);
    const controller=new AbortController();
    const second=assert.rejects(listen(1,controller.signal),{name:'AbortError'});
    await observe(()=>s.activity().presence===2);
    assert.equal((await watch).status,204);
    for (const i of [0,1]) {
        const current=await read(i);
        assert.equal(current.audioPresenceReady,true);
        assert.equal(current.audioLeaseRenewed,false);
        const crossed=await read(i,tokens[1-i].presenceID);
        assert.equal(crossed.audioSessionCurrent,false);
        assert.equal(crossed.audioPresenceReady,false);
        assert.equal((await renew(i)).audioLeaseRenewed,true);
    }
    controller.abort();
    await second;
    await observe(()=>s.activity().presence===1);
    assert.equal((await read(0)).audioPresenceReady,false);
    for (const i of [0,1]) assert.equal((await renew(i)).audioLeaseRenewed,false,'listener grace');
    await s.submit(0,'hangup',{callID});
    assert.equal((await first).status,409);
});

test('service stop closes relay, waiters and presence before a provider can finish',async t=>{
    const entered=Promise.withResolvers(), finish=Promise.withResolvers();
    const s=await service(t,{media:fakeMedia({async end(){entered.resolve();return finish.promise;}})});
    await s.both();
    const base=await s.listen();
    const callID=await s.pair();
    const {presenceID}=await s.token(0,callID);
    const channel=(path,headers)=>fetch(base+'/'+path,{method:'POST',headers:{authorization:s.auth(0),...headers},
        signal:AbortSignal.timeout(4000)});
    const presence=channel('presence',{'x-sc-presence':presenceID});
    await s.submit(0,'relayPush',{callID,seq:1,data:'AA=='});
    const state=await s.post(1,'state',{callID});
    const watch=channel('changes',{'x-sc-version':state.headers.get('x-sc-version')});
    const pull=s.post(0,'relayPull',{callID,after:0});
    await observe(()=>s.activity().watchers===1 && s.activity().presence===1 && s.activity().pulls===1);
    const drain=s.shutdown(3000);
    assert.equal(s.shutdown(),drain);
    assert.equal(s.diagnosticState().running,false);
    assert.ok(Object.values(s.activity()).every(n=>n===0));
    await entered.promise;
    assert.equal((await watch).status,503);
    assert.equal((await presence).status,409);
    assert.equal((await pull).status,409);
    await assert.rejects(s.submit(0,'call'),{status:503});
    finish.resolve({room:'confirmed'});
    assert.equal(await drain,true);
});

test('one session cannot enroll both slots and retries change no enrollment bytes',async t=>{
    const s=await service(t);
    const bytes=()=>readFileSync(join(s.directory,'state.json'));
    const before=bytes();
    const {session}=s.registrations[0];
    await assert.rejects(s.handle('/register',{...s.registrations[1],session}),{status:409});
    assert.equal((await s.enroll(0)).session,session);
    await assert.rejects(s.handle('/register',{...s.registrations[0],session:randomBytes(32).toString('hex')}),{status:403});
    assert.ok(bytes().equals(before));
    await s.both();
    const saved=bytes();
    await s.pair();
    assert.ok(bytes().equals(saved));
});

test('disconnected token response blocks another issue for the uncertain session until End',async t=>{
    const entered=Promise.withResolvers(), finish=Promise.withResolvers();
    let count=0;
    const s=await service(t,{media:fakeMedia({async issue(){
        if (++count===2) { entered.resolve(); await finish.promise; }
        return fakeGrant;
    }})});
    await s.both();
    await s.listen();
    const callID=await s.pair(), first=await s.token(0,callID);
    const abort=new AbortController(), body=requestToken(callID);
    const loss=assert.rejects(s.post(0,'token',body,{signal:abort.signal}),{name:'AbortError'});
    await entered.promise;
    abort.abort();
    await loss;
    await observe(()=>s.activity().uncertain===1);
    finish.resolve();
    await observe(()=>s.activity().issuing===0);
    await assert.rejects(s.token(0,callID,body.requestID),{status:409});
    await assert.rejects(s.token(0,callID),{status:409});
    const state=await s.submit(0,'state',{callID,audioCall:callID,audioSession:first.presenceID});
    assert.equal(state.audioLeaseRenewed,false);
    assert.equal(state.audioSessionCurrent,false);
    assert.equal(count,2);
    await s.submit(1,'hangup',{callID});
    const next=await s.pair();
    assert.equal((await s.token(0,next)).callID,next);
});

test('tokens have a fixed audience, unique requests and only the last replacement can confirm',async t=>{
    let now=1800000000000;
    const s=await service(t,{now:()=>now,media:fakeMedia()});
    await s.both();
    const callID=await s.pair();
    const {descriptor}=await s.submit(0,'state');
    const first=await s.token(0,callID), second=await s.token(1,callID);
    for (const [i,token] of [first,second].entries()) {
        assert.equal(token.participant,descriptor['participant'+(i+1)]);
        assert.equal(token.room,'securecom-'+callID);
        assert.equal(token.url,fakeGrant.url);
        await assert.rejects(s.token(i,callID,token.requestID),{status:409});
        await assert.rejects(s.token(i,callID,token.participant),{status:409});
        await assert.rejects(s.token(i,callID,token.presenceID),{status:409});
    }
    now+=27000;
    const john=await s.token(0,callID);
    const mark=await s.token(1,callID);
    assert.ok(john.recoveryID && mark.recoveryID && john.recoveryID!==mark.recoveryID);
    const base=await s.listen();
    const listeners=[john,mark].map((grant,i)=>fetch(base+'/presence',{method:'POST',
        headers:{authorization:s.auth(i),'x-sc-presence':grant.presenceID},signal:AbortSignal.timeout(5000)}));
    await observe(()=>s.activity().presence===2);
    const renew=(i,grant,rev)=>s.submit(i,'state',{callID,audioCall:callID,audioSession:grant.presenceID,recoveryID:rev});
    for(const [i,token,recovery] of [[0,first,mark.recoveryID],[1,second,mark.recoveryID],
        [0,john,john.recoveryID],[1,mark,undefined],[1,mark,randomUUID()]]) {
        const view=await renew(i,token,recovery);
        assert.equal(view.audioLeaseRenewed,false);
        assert.equal(view.audioLeaseRemainingMs,8000);
        assert.deepEqual(view.awaitingAudio,people);
    }
    const partial=await renew(0,john,mark.recoveryID);
    assert.deepEqual(partial.awaitingAudio,['Mark']);
    assert.equal(partial.audioLeaseRemainingMs,8000);
    const complete=await renew(1,mark,mark.recoveryID);
    assert.deepEqual(complete.awaitingAudio,[]);
    assert.equal(complete.audioLeaseRemainingMs,35000);
    assert.equal(complete.recoveryID,mark.recoveryID);
    await s.submit(0,'hangup',{callID});
    for (const response of await Promise.all(listeners)) assert.equal(response.status,409);
});

test('provider errors and mismatched or oversized credentials never reach a client',async t=>{
    const secret=randomID();
    const results=[{...fakeGrant,url:'ws://127.0.0.1:7881'}, {token:'x'.repeat(16384),url:fakeGrant.url},
        {...fakeGrant,token:'token with spaces'},new Error(secret),{...fakeGrant,private:secret}];
    const s=await service(t,{record:true,media:fakeMedia({async issue(){
        const data=results.shift();
        if (data instanceof Error) throw data;
        return data;
    }})});
    await s.both();
    await s.listen();
    const callID=await s.pair();
    for(let i=0;i<5;i++) {
        const request=requestToken(callID);
        const reply=await s.post(0,'token',request), body=await reply.text();
        assert.equal(reply.status,i<4?503:200);
        assert.ok(body.length<=16384 && !body.includes(secret));
        if(i===4) assert.equal(JSON.parse(body).requestID,request.requestID);
        else assert.ok(!body.includes(fakeGrant.token));
    }
    assert.ok(await s.diagnostics.close());
    assert.ok(!readFileSync(s.diagnostics.file,'utf8').includes(secret));
});
