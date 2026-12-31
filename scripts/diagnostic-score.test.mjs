import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { merge } from './diagnostics.mjs';

// Supply only public synthetic streams to the real blind reader. Generate the
// ordinary analysis independently and freeze the expected delay in this process.
function fixture(lab, run, type) {
    const dir = join(lab,'lab',run,'review-001');
    mkdirSync(dir,{recursive:true});
    const call = 'f'.repeat(24), streams = { A:[], B:[], N:[] };
    function emit(source, ms, kind, fields={}) {
        const list = streams[source];
        list.push({ v:1, run, source, epoch:({A:'a', B:'b', N:'c'})[source].repeat(32),
            seq:list.length+1, ms, wall:1800000000000+ms, kind, ...fields });
    }
    for (const source of Object.keys(streams)) {
        emit(source,0,'begin',{build:'d'.repeat(64),os:'27.2',mode:'fixture'});
    }
    emit('N',10,'created',{call});
    let op = 0;
    const delay = type==='slow' ? 99 : 9;
    function exchange(label, ms, route, granted, drop=false) {
        const req = (++op).toString().repeat(24);
        const common = {route,req,call}, server = {...common,op,label};
        const local = {call,ended:false,granted,required:label==='B'&&!granted?'pending':'verified',
            peerRequired:label==='A'&&!granted?'pending':'verified'};
        const elapsed = route==='approve' ? delay : 8;
        emit(label,ms,'send',common);
        emit('N',ms+2,'receipt',{...server,link:'linked'});
        emit('N',ms+3,'auth',{...server,slot:label==='A'?1:2});
        if (route==='approve') {
            emit('N',ms+4,'decision',{...server,required:'verified',optional:'verified'});
            emit('N',ms+5,'approved',{...server,granted});
        }
        emit('N',ms+6,'snapshot',{...server,ended:false,granted,required:'verified',peerRequired:granted?'verified':'pending'});
        emit('N',ms+elapsed+2,'reply',{...server,status:200});
        emit('N',ms+elapsed+3,'finish',{...server,status:200});
        if (drop) {
            emit(label,ms+elapsed+4,'transport',{...common,reason:'timeout'});
            return;
        }
        emit(label,ms+elapsed+4,'response',{...common,status:200});
        emit(label,ms+elapsed+5,'decoded',{...local,...common});
        emit(label,ms+elapsed+6,'applied',{...local,appliedRequest:req});
    }
    exchange('A',20,'approve',false,type==='interrupted');
    exchange('B',180,'state',false);
    exchange('B',220,'approve',true);
    exchange('A',360,'state',true);
    for (const source of ['A','B']) {
        emit(source,400,'permission',{op:9,reason:'success',call});
        emit(source,410,'publish',{op:9,reason:'success'});
        for (const i of [1,2]) for (const kind of ['incoming','outgoing']) {
            emit(source,420+i,kind,{op:9,track:2,packets:i,sampleUs:1000*i});
        }
        emit(source,512,'applied',{ended:true,call});
        emit(source,520,'stopped',{op:9,reason:'confirmed'});
    }
    emit('N',500,'revoked',{call});
    emit('N',505,'delete',{call,reason:'confirmed'});
    for (const source of Object.keys(streams)) emit(source,610,'end',{drops:0});
    const files = Object.entries(streams).map(([source,list])=>{
        const rows = list.map(x=>JSON.stringify(x)).join('\n')+'\n';
        writeFileSync(join(dir,source+'.ndjson'),rows);
        return rows;
    });
    writeFileSync(join(dir,'analysis.json'),JSON.stringify(merge(files).analysis));
    writeFileSync(join(dir,'reviewer.md'),'Synthetic offline input.\n');
    writeFileSync(join(lab,run+'.provider'),'Active microphones: 2\nRooms: 0\n');
    return JSON.stringify({type,actual:delay});
}

test('blind scoring retains both phones and names each unknown when evidence is withheld', t => {
    const lab = mkdtempSync(join(tmpdir(),'sc-score-'));
    t.after(()=>rmSync(lab,{recursive:true,force:true}));
    const runs = ['a','b','c'].map(c=>c.repeat(32));
    const truth = ['ordinary','slow','interrupted'].map((type,i)=>fixture(lab,runs[i],type));
    const file = join(lab,'truth.ndjson');
    writeFileSync(file,truth.join('\n')+'\n');
    const score = spawnSync(process.execPath,[join(import.meta.dirname,'diagnostic-score.mjs'),lab,file,...runs],
        {cwd:lab,env:{},encoding:'utf8'});
    assert.equal(score.status,0,score.stderr);
    for (const run of runs) {
        const answers = [0,1,2].map(i=>JSON.parse(readFileSync(join(lab,run+'-'+i+'.blind.json'))));
        assert.deepEqual(answers.map(x=>x.phones.map(p=>p.source)),[['A','B'],['A','B'],['A','B']]);
        assert.deepEqual(answers.map(x=>x.attempts.map(a=>a.decision.code)),[
            ['accepted','accepted'],['unknown','unknown'],['unknown','accepted']]);
    }
});
