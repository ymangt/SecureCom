import { suite, otherSuite } from './peer-tls-profile.mjs';
import test from 'node:test';
import assert from 'node:assert/strict';
import { generateKeyPairSync, randomUUID, randomBytes, sign } from 'node:crypto';
import { ApprovalWindow } from './peer-tls-service.mjs';
import { parsePush, RelayLane } from './peer-tls-relay.mjs';

const encode=obj=>Buffer.from(JSON.stringify(obj));
const epoch=1_800_000_000_000;
function fixture() {
    const callID=randomUUID();
    const clock={ms:epoch};
    const service=new ApprovalWindow(callID,()=>clock.ms);
    function issue(slot,{comparison=true}={}) {
        const device=generateKeyPairSync('ml-dsa-65');
        const ecdsa=generateKeyPairSync('ec',{namedCurve:'prime256v1'});
        const challengeID=randomUUID();
        // Opaque input for admission tests only. The interop run uses the actual codec.
        const message=randomBytes(224);
        const spki=generateKeyPairSync('ml-dsa-65').publicKey.export({type:'spki',format:'der'});
        service.issue(slot,{device:device.publicKey,ecdsa:comparison ? ecdsa.publicKey : null,
            challengeID,issuedAt:clock.ms,expires:clock.ms+60000,spki,nonce:randomBytes(32),message});
        const request={protocol:'sc3',suite,callID,challengeID,audioLease:'v2',
            mlDsaSignature:sign(null,message,device.privateKey).toString('base64')};
        const optional=sign('sha256',message,ecdsa.privateKey).toString('base64');
        const wrong=sign('sha256',Buffer.concat([message,Buffer.of(10)]),ecdsa.privateKey).toString('base64');
        return {request,optional,wrong};
    }
    return {callID,clock,service,issue};
}

test('P-256 is informational and can never replace ML-DSA-65',()=>{
    for(const mode of ['valid','invalid','wrongMessage','absent','unavailable']) {
        const {service,issue}=fixture();
        const {request,optional,wrong}=issue(1,{comparison:mode!=='unavailable'});
        if(mode!=='absent') request.ecdsaSignature=mode==='invalid'?'AA==':optional;
        if(mode==='wrongMessage') request.ecdsaSignature=wrong;
        assert.equal(service.approve(1,encode(request)),mode==='wrongMessage'?'invalid':mode);
        assert.throws(()=>service.lane(1));
        const second=issue(2);
        const bad=Buffer.from(second.request.mlDsaSignature,'base64');
        bad[17]^=1;
        assert.throws(()=>service.approve(2,encode({...second.request,mlDsaSignature:bad.toString('base64'),
            ecdsaSignature:second.optional})));
        assert.throws(()=>service.approve(2,encode(second.request)));
        assert.deepEqual(service.acceptedSlots,[1]);
        assert.throws(()=>service.records());
    }
});

test('identity, suite, schema, duplicate fields and canonical Base64 are mandatory',()=>{
    for(const patch of [{callID:randomUUID()},{protocol:'sc2'},{suite:otherSuite},{challengeID:randomUUID()},
        {audioLease:'v1'},{unknown:1},{mlDsaSignature:undefined},{mlDsaSignature:null},
        {ecdsaSignature:'AQ'},{ecdsaSignature:null},{ecdsaSignature:Buffer.alloc(73).toString('base64')}]) {
        const {service,issue}=fixture();
        const {request}=issue(1);
        assert.throws(()=>service.approve(1,encode({...request,...patch})));
        assert.deepEqual(service.acceptedSlots,[]);
    }
    const {service,issue}=fixture();
    const {request}=issue(1);
    const body=JSON.stringify(request);
    assert.throws(()=>service.approve(1,Buffer.from(body.slice(0,-1)+',  }')));
    for(const prefix of [`"suite":"${suite}",`,`"su\\u0069te":"${suite}",`,'"callID":"other",']) {
        assert.throws(()=>service.approve(1,Buffer.from('{'+prefix+body.slice(1))));
    }
    assert.throws(()=>service.approve(2,encode(request)));
    assert.equal(service.approve(1,encode(request)),'absent');
    assert.throws(()=>service.approve(1,encode(request)));
    assert.throws(()=>issue(1));
});

test('a replaced challenge is invalid and a second submission cannot overwrite acceptance',async()=>{
    const {service,issue}=fixture();
    const old=issue(1), current=issue(1);
    assert.throws(()=>service.approve(1,encode(old.request)));
    const results=await Promise.allSettled([0,1].map(async()=>service.approve(1,encode(current.request))));
    assert.equal(results.filter(row=>row.status==='fulfilled').length,1);
    const next=issue(2);
    service.approve(2,encode(next.request));
    assert.equal(service.records()[0].challengeID,current.request.challengeID);
    assert.ok(Object.isFrozen(service.records()[0]));
    assert.ok(!Object.hasOwn(service.records()[0],'ecdsaSignature'));
    service.close();
    assert.throws(()=>service.records());
});

test('challenge, second approval and lease each reject equality and lateness in either order',()=>{
    for(const first of [1,2]) for(const offset of [-1,0,1]) {
        const f=fixture();
        const challenge=f.issue(first);
        f.clock.ms=epoch+60000+offset;
        const tryOne=()=>f.service.approve(first,encode(challenge.request));
        if(offset===-1) tryOne(); else assert.throws(tryOne);

        const g=fixture();
        g.service.approve(first,encode(g.issue(first).request));
        g.clock.ms+=10000;
        const other=g.issue(3-first);
        g.clock.ms=epoch+60000+offset;
        const complete=()=>g.service.approve(3-first,encode(other.request));
        if(offset===-1) complete(); else assert.throws(complete);

        const h=fixture();
        h.service.approve(first,encode(h.issue(first).request));
        h.clock.ms+=10;
        h.service.approve(3-first,encode(h.issue(3-first).request));
        const lane=h.service.lane(first);
        h.clock.ms+=35000+offset;
        const send=()=>lane.push({protocol:'sc3',suite,callID:h.callID,seq:1,data:'AA=='});
        if(offset===-1) { assert.equal(send(),1); assert.equal(h.service.records().length,2); }
        else { assert.throws(send); assert.throws(()=>h.service.records()); }
    }
});

test('expiry during verification cannot commit the approval',()=>{
    const f=fixture();
    const {request}=f.issue(1);
    let reads=0;
    Object.defineProperty(f.clock,'ms',{get:()=>epoch+59999+reads++});
    assert.throws(()=>f.service.approve(1,encode(request)));
    assert.deepEqual(f.service.acceptedSlots,[]);
});

test('time spent creating lanes cannot extend either participant’s lease',()=>{
    const f=fixture();
    f.service.approve(1,encode(f.issue(1).request));
    const second=f.issue(2);
    let time=epoch;
    Object.defineProperty(f.clock,'ms',{get:()=>time++});
    f.service.approve(2,encode(second.request));
    const deadline=f.service.records()[1].acceptedAt+35000;
    const lanes=[f.service.lane(1),f.service.lane(2)];
    for(const lane of lanes) {
        time=deadline;
        assert.throws(()=>lane.push({protocol:'sc3',suite,callID:f.callID,seq:1,data:'AA=='}));
        assert.equal(lane.depth,0);
    }
});

test('relay lifetime is scoped to the original call, including after wakeup',async()=>{
    for(const end of ['shutdown','replace','abort','expiry']) {
        const f=fixture();
        for(const slot of [1,2]) f.service.approve(slot,encode(f.issue(slot).request));
        const lane=f.service.lane(1), other=f.service.lane(2);
        const c=new AbortController();
        const result=assert.rejects(lane.pull(f.callID,0,{signal:c.signal}));
        const packet={protocol:'sc3',suite,callID:f.callID,seq:1,data:'AA=='};
        lane.push(packet);
        if(end==='abort') c.abort();
        else if(end==='expiry') f.clock.ms+=35000;
        else f.service.close();
        await result;
        assert.equal(lane.depth,0);
        assert.throws(()=>lane.push(packet));
        if(end==='replace') {
            const fresh=new RelayLane(randomUUID());
            assert.throws(()=>fresh.push(packet));
            assert.equal(fresh.depth,0);
        }
        if(end==='abort') assert.equal(other.push(packet),1);
        f.service.close();
    }
});

test('bounded idle pull, wake and shutdown do not starve the opposite direction',async()=>{
    const f=fixture();
    for(const slot of [1,2]) f.service.approve(slot,encode(f.issue(slot).request));
    const lane=f.service.lane(1), other=f.service.lane(2);
    await assert.rejects(new RelayLane(f.callID).pull(f.callID,0,{timeout:6001}));
    const waiting=lane.pull(f.callID,0);
    other.push({protocol:'sc3',suite,callID:f.callID,seq:1,data:'AQ=='});
    assert.equal((await other.pull(f.callID,0)).seq,1);
    assert.equal(await waiting,null);
    const stopped=assert.rejects(lane.pull(f.callID,0));
    f.service.close();
    await stopped;
});

test('enforce the encoded limit before decoding escaped text',()=>{
    const original={protocol:'sc3',suite,callID:randomUUID(),seq:1,data:Buffer.alloc(4096,255).toString('base64')};
    const escaped=JSON.stringify(original).replaceAll('/','\\/');
    for(const n of [16383,16384,16385]) {
        const body=Buffer.from(escaped.padEnd(n,' '));
        assert.equal(body.length,n);
        if(n<=16384) assert.deepEqual(parsePush(body),original);
        else assert.throws(()=>parsePush(body));
    }
});
