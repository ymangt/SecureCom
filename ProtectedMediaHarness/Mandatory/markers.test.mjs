import test from 'node:test';
import assert from 'node:assert/strict';
import {syntheticAudio} from '../../scripts/synthetic-audio.mjs';
import {concealment,decodeMarkers} from './markers.mjs';

function frames(slot=0) {
    const pcm=syntheticAudio(slot?'B':'A');
    return Array.from({length:50},(_,i)=>Buffer.concat(
        Array(7).fill(pcm.subarray(i*1920,(i+1)*1920))));
}
function decode(blocks,slot=0) {
    const pcm=Buffer.concat(blocks);
    return decodeMarkers(pcm,Array.from({length:pcm.length/960},(_,i)=>1+i*10000000),slot);
}

test('all 50 known labels including both edges, both directions and padding',()=>{
    for(const slot of [0,1]) {
        const z=Buffer.alloc(9600);
        const result=decode([z,...frames(slot),z],slot);
        assert.equal(result.ok,true);
        assert.equal(result.count,50);
        assert.equal(result.min,14);
        assert.equal(result.silent,20);
        assert.equal(result.duration,7000);
        assert.equal(result.first,100000001);
        assert.equal(result.last,7090000001);
    }
});
test('empty, partial and misordered callbacks are invalid',()=>{
    for(const [size,times] of [[0,[]],[959,[1]],[1920,[2,2]],[1920,[3,1]],[1920,[1,NaN]]])
        assert.throws(()=>decodeMarkers(Buffer.alloc(size),times,0),/telemetry/);
});
test('silence, wrong source and missing first, middle or final tones are detected',()=>{
    assert.equal(decode([Buffer.alloc(700*960)]).ok,false);
    assert.equal(decode(frames(1)).ok,false);
    for(const i of [0,24,49]) {
        const f=frames();
        f[i]=Buffer.alloc(f[i].length);
        assert.equal(decode(f).ok,false);
    }
});
test('reject swapped, repeated, out-of-order and single interposed marker windows',()=>{
    const f=frames();
    assert.equal(decode(f.toSpliced(3,2,f[4],f[3])).ok,false);
    assert.equal(decode(f.toSpliced(9,0,f[8])).ok,false);
    assert.equal(decode(f.toSpliced(20,0,f[16])).ok,false);
    assert.equal(decode(f.toSpliced(8,0,f[4].subarray(0,960))).ok,false);
});
test('a dropped 20 ms interval within a label preserves all observed identities',()=>{
    const f=frames();
    f[3].fill(0,3*1920,4*1920);
    const result=decode(f);
    assert.equal(result.ok,true);
    assert.equal(result.min,12);
});

test('NetEq sample changes partition at both observed edges without losing counts',()=>{
    const edges={first:20,last:40};
    const t={concealedAt:[10,20,40,50],concealedSamples:[1,2,3,4],concealed:10};
    assert.deepEqual(concealment(t,edges),[1,5,4]);
    for (const bad of [{concealed:9},{concealedAt:[10,40,40,50]},{concealedSamples:[1,2,3]},
        {concealedSamples:[1,-2,3,8]}]) assert.throws(()=>concealment({...t,...bad},edges));
});
