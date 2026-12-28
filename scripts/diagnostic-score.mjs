import { spawnSync } from 'node:child_process';
import { readFileSync, writeFileSync, readdirSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import assert from 'node:assert/strict';
import { approvalStarts, requireCoverage } from './diagnostic-coverage.mjs';

const [lab,truthFile,...runs]=process.argv.slice(2);
const reader=fileURLToPath(new URL('./independent-reader.mjs',import.meta.url));
const reports=[];
assert.ok(runs.length, 'Expected at least one held-out run');
for (const run of runs) {
    const path=join(lab,'lab',run,'review-001');
    const files=readdirSync(path).filter(n=>n.endsWith('.ndjson'));
    const guide=readFileSync(join(path,'reviewer.md'),'utf8');
    const original=files.map(f=>readFileSync(join(path,f),'utf8').trim().split('\n').map(JSON.parse));
    const send=original.flat().find(e=>e.source==='A' && e.kind==='send' && e.route==='approve');
    const subjects=[original,original.filter(f=>f[0].source!=='N'),
        original.map(f=>f.filter(e=>!(e.kind==='receipt' && e.req===send.req)))];
    const results=subjects.map((streams,i)=>{
        const child=spawnSync(process.execPath,['--permission','--allow-fs-read='+reader,reader],
            {input:JSON.stringify({streams,guide}),env:{},cwd:lab,encoding:'utf8'});
        assert.equal(child.status,0,child.stderr);
        const refs=new Set(streams.flat().map(e=>e.source+'/'+e.epoch.slice(0,10)+'/'+e.seq));
        const citations=child.stdout.match(/[ABN]\/[0-9a-f]{10}\/\d+/g)??[];
        assert.ok(citations.every(c=>refs.has(c)));
        writeFileSync(join(lab,run+'-'+i+'.blind.json'),child.stdout,{mode:0o400,flag:'wx'});
        return JSON.parse(child.stdout);
    });
    reports.push({results,starts:approvalStarts(original.flat())});
}
// Only after every answer is frozen, access held-out assertions and the generated reports.
const truth=readFileSync(truthFile,'utf8').trim().split('\n').map(JSON.parse);
assert.equal(reports.length,truth.length);
for (const [i,{results,starts}] of reports.entries()) {
    const [full,noNode,noReceipt]=results;
    assert.deepEqual(starts.map(ref=>ref.split('/')[0]),['A','B']);
    for (const report of results) {
        requireCoverage(report.attempts,report.phones.map(x=>x.source),starts,['A','B']);
        assert.deepEqual(report.missing,report===noNode?['N']:[]);
    }
    const expected=truth[i], run=runs[i];
    const provider=readFileSync(join(lab,run+'.provider'),'utf8').trim().split('\n');
    const counts=provider.filter(x=>x.includes('Active microphones: 2')).length;
    assert.ok(counts>0 && provider.at(-1).includes('Rooms: 0'));
    assert.equal(full.created.code,'created');
    assert.equal(full.deletion.code,'confirmed');
    assert.equal(full.revocation.code,'revoked');
    assert.equal(full.attempts.length,2);
    const analysis=JSON.parse(readFileSync(join(lab,'lab',run,'review-001','analysis.json')));
    assert.deepEqual(analysis.approvals.map(x=>x.start).sort(),starts);
    const widths=[];
    for (const [j,attempt] of full.attempts.entries()) {
        assert.equal(attempt.decision.code,'accepted');
        assert.equal(attempt.grant,j===1);
        assert.equal(attempt.client.code,j===0 && expected.type==='interrupted'?'transport':'response');
        assert.equal(!!attempt.applied,attempt.client.code==='response');
        assert.equal(attempt.optional,'verified');
        const match=analysis.approvals.find(x=>x.start===attempt.start);
        assert.equal(match.authority,'accepted');
        assert.equal(match.client,attempt.client.code);
        assert.ok(Math.abs(match.elapsedMs-attempt.elapsed)<0.01);
        const effect=analysis.effects.find(e=>e.decision===attempt.decision.ref && e.applied===attempt.peer?.ref);
        assert.ok(effect);
        const [lo,hi]=attempt.peer.range;
        assert.ok(effect.low<=hi && effect.high>=lo);
        widths.push([hi-lo,effect.high-effect.low]);
    }
    for (const phone of full.phones) {
        assert.ok(phone.incoming && phone.outgoing && phone.ended);
        assert.equal(phone.publish.code,'success');
        assert.equal(phone.stopped.code,'confirmed');
    }
    assert.equal(noNode.revocation.code,'unknown');
    assert.deepEqual(noNode.attempts.map(x=>[x.decision.code,x.grant]),starts.map(()=>['unknown',null]));
    assert.deepEqual(noReceipt.attempts.map(x=>[x.decision.code,x.grant]),[['unknown',null],['accepted',true]]);
    const observed=full.attempts[0].server;
    assert.ok(observed>=expected.actual-1 && observed<expected.actual+50);
    console.log({run:run.slice(0,8),type:expected.type,actual:expected.actual,observed,widths,counts});
}
