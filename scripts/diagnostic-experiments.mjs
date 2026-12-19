// Disposable deterministic policy trials. No real transport or phone data.
import assert from 'node:assert/strict';
import { mkdtempSync, appendFileSync, readFileSync, rmSync } from 'node:fs';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import { calibration } from './diagnostics.mjs';

const root = mkdtempSync(join(tmpdir(), 'sc-policy-'));
try {
    for (const [name,online] of Object.entries({
        normal:[true,true,true], offlineStart:[false,true,true],
        terminated:[false,false], outage:[true,false,false],
    })) {
        let sent = 0, attempts = 0;
        const file = join(root,name);
        for (const [i, up] of online.entries()) {
            appendFileSync(file, JSON.stringify({ seq:i+1 })+'\n', { mode:0o600 });
            if (i % 2 === 0 || i === online.length - 1) {
                attempts++;
                if (up) sent = readFileSync(file,'utf8').trim().split('\n').length;
            }
        }
        const local = readFileSync(file,'utf8').trim().split('\n').length;
        console.log(name, { local, sent, attempts, needRecovery:local !== sent });
    }
} finally { rmSync(root, { recursive:true }); }

for (const capacity of [16,64,128,256]) {
    const queue = [];
    for (let i=0; i<100; i++) if (queue.length < capacity) queue.push(i);
    console.log({ capacity, lost:100-queue.length });
}
const tracks = [[1,10],[1,12],[1,12],[2,5],[1,13],[1,2],[1,15]];
for (const stride of [1,2,3]) {
    const history = tracks.filter((_,i) => i % stride === 0);
    const changed = history.filter(([id],i) => i && id !== history[i-1][0]).length;
    const resets = history.filter(([id,n],i) => i && id === history[i-1][0] && n < history[i-1][1]).length;
    console.log({ stride, changed, resets });
}
for (const [up,down] of [[5,5],[1,99],[99,1]]) {
    const sample = calibration({ linked:true, send:{ ms:0,seq:1,epoch:'A',source:'A' },
        receipt:{ ms:500+up,epoch:'N',source:'N',seq:1 }, reply:{ ms:502+up,epoch:'N',source:'N',seq:2,status:200 },
        response:{ ms:up+down+2,seq:2,epoch:'A',source:'A',status:200 } });
    assert.ok(sample.low <= 500 && sample.high >= 500);
    console.log({ up,down,midpointError:(sample.high+sample.low)/2-500, low:sample.low,high:sample.high });
}
