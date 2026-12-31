import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { valid } from '../Backend/evidence.mjs';
import { checkAudio, syntheticAudio } from './synthetic-audio.mjs';

test('public PCM bytes match the isolated Swift fixture in both directions',()=>{
    const expected={A:'e8e27b9ab4099319fb7cd6c77aec151e570c5eaaea9f1d3e4b7685df483bd288',
        B:'77709d2edf7ce9a7f5b7e669c2156d3d43c0b6d2b8b87d59bc4890b5db8b3fb4'};
    for (const source of ['A','B'])
        assert.equal(createHash('sha256').update(syntheticAudio(source)).digest('hex'),expected[source]);
});

test('both fixture directions match at reduced gain and reject the other source',()=>{
    for (const source of ['A','B']) {
        const pcm=syntheticAudio(source);
        assert.equal(pcm.length,96000);
        assert.deepEqual(pcm,syntheticAudio(source));
        for (let i=0;i<pcm.length;i+=2) pcm.writeInt16LE(pcm.readInt16LE(i)/2,i);
        assert.equal(checkAudio(source,pcm).ok,true);
        assert.equal(checkAudio(source==='A'?'B':'A',pcm).mismatches.length,50);
    }
});

test('silence, missing edges and a middle gap cannot pass on aggregate similarity',()=>{
    const pcm=syntheticAudio('A');
    assert.equal(checkAudio('A',Buffer.alloc(pcm.length)).mismatches.length,50);
    for (const invalid of [pcm.subarray(2),pcm.subarray(0,-2),Buffer.concat([pcm,pcm])]) {
        assert.deepEqual(checkAudio('A',invalid),{ok:false,issue:'length'});
    }
    for (const block of [0,17,49]) pcm.fill(0,1920*block,1920*(block+1));
    assert.deepEqual(checkAudio('A',pcm),{ok:false,mismatches:[0,17,49]});
});

test('diagnostic schema rejects synthetic secret and audio fields on app and backend events',()=>{
    for (const source of ['A','B','N']) {
        const event={source,v:1,run:'a'.repeat(32),epoch:'b'.repeat(32),seq:1,wall:1,ms:0,kind:'cutoff'};
        assert.equal(valid(event),true);
        for (const field of ['mediaKey','privateKey','sharedSecret','safetyNumber','token','pcm','audio','reason']) {
            assert.equal(valid({...event,[field]:'fixture-private-canary'}),false);
        }
    }
});
