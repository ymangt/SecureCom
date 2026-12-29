import {execFileSync} from 'node:child_process';
import {createHash} from 'node:crypto';
import assert from 'node:assert/strict';
const c=(...items)=>Buffer.concat(items.map(item=>Buffer.from(item)));
function field(bytes) {
    const n=Buffer.byteLength(bytes);
    return c([n>>>8,n&255],bytes);
}
const hash=(...x)=>createHash('sha256').update(c(...x)).digest();
const t=Buffer.from(Array.from({length:32},(_,i)=>i));
const a=Buffer.from('0000000000000007','hex'),b=Buffer.from('0000000000010000','hex');
const frames=[];
for (const n of [1,2,3]) {
    const r=n===1?[0]:c([1],Buffer.from('1111111111114111811111111111111'+n,'hex'));
    const g=hash(field('SecureCom SFrame media v3'),t,[0,0,0,n],r);
    const B=hash(field('SecureCom SFrame tracks v3'),g,field('TR_slot1'),field('TR_slot2'));
    for(const slot of [1,2]) {
        for(const [type,payload] of [[1],[2],[3,r],[4,r],[5,c(g,field('TR_slot'+slot))],[6,B],[7,B],
            [14,c(B,[slot],slot===1?a:b)],[15,c(B,a,b)],[8],[9],[12],[10,r],[11]]) {
            frames.push(field(c([type,slot,0,0,0,type<=2?0:n],t,payload??[])).toString('base64'));
        }
    }
}
const output=execFileSync(process.argv[2],{encoding:'utf8'}).trim().split('\n');
assert.deepEqual(output,frames);
console.log(`${frames.length} Swift/Node control encodings, fragments, coalescing, rejection and 13 receiver progress scenarios passed`);
