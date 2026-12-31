// Opt-in after --stage-only. Exercise real loopback servers and copied
// resources. Neither the normal enrollment directories nor Current are used.
import assert from 'node:assert/strict';
import {spawn} from 'node:child_process';
import {generateKeyPairSync, randomBytes, randomUUID} from 'node:crypto';
import {once} from 'node:events';
import {appendFileSync, cpSync, existsSync, mkdtempSync, readFileSync, renameSync, rmSync, writeFileSync} from 'node:fs';
import {join} from 'node:path';
import {test} from 'node:test';
import {setTimeout as delay} from 'node:timers/promises';
import {pathToFileURL} from 'node:url';
import {checkRuntime} from '../scripts/diagnostic-inventory.mjs';
import {directory} from './private.mjs';

const project=join(import.meta.dirname,'..');
const app=process.env.SC_STAGED_DIAGNOSTICS;
const profile={mode:'simulator',host:'127.0.0.1',port:18444,ports:[8787,7880,7882],
    approval:'http://127.0.0.1:8787',executable:process.env.SECURECOM_LIVEKIT_BIN ??
        join(project,'Backend/private/bin/livekit-server')};
const version={protocol:'sc3',suite:'0002'};

async function post(route,body,session,status=200) {
    const response=await fetch(profile.approval+'/'+route,{
        method:'POST',headers:{'content-type':'application/json',...(session?{authorization:'Bearer '+session}:{})},
        body:JSON.stringify(body),signal:AbortSignal.timeout(3000),redirect:'error',
    });
    assert.equal(response.status,status,route);
    return response.json();
}
async function terminal(backend,enrollment,testBody) {
    const env={SC_SIMULATOR_PROFILE:enrollment,SECURECOM_LIVEKIT_BIN:profile.executable,PATH:process.env.PATH};
    const child=spawn(process.execPath,['start.mjs'],{cwd:backend,env,stdio:['ignore','pipe','ignore']});
    const finished=once(child,'exit');
    try {
        let ready=false;
        child.stdout.on('data',data=>{ if(data.includes('SecureCom on '+profile.approval)) ready=true; });
        const limit=performance.now()+15000;
        while(!ready) {
            assert.ok(child.exitCode===null && performance.now()<limit,'Temporary Terminal service failed to start');
            await delay(30);
        }
        await testBody();
    } finally {
        if (child.exitCode===null) child.kill();
        assert.equal((await finished)[0],0);
    }
}
async function register(folder) {
    const codes=JSON.parse(readFileSync(join(folder,'setup-codes.json')));
    const members=[];
    for (const user of ['John','Mark']) {
        const {publicKey}=generateKeyPairSync('ml-dsa-65');
        const mlDsaPublicKey=publicKey.export({format:'der',type:'spki'}).subarray(-1952).toString('base64');
        const session=randomBytes(32).toString('hex');
        const reply=await post('register',{code:codes[user],user,session,mlDsaPublicKey});
        assert.ok(reply.session===session);
        members.push({session,mlDsaPublicKey});
    }
    return members;
}
async function verify(members) {
    for (const {session} of members) {
        const result=await post('directory',version,session);
        assert.equal(result.approvalOrigin,profile.approval);
        assert.equal(result.mediaOrigin,'ws://127.0.0.1:7880');
        assert.equal(result.entries.length,2);
        for (const [i,entry] of result.entries.entries())
            assert.ok(entry.slot===i+1 && entry.mlDsaPublicKey===members[i].mlDsaPublicKey);
    }
}

test('staged resources and Terminal agree on both isolated enrollment profiles',
    {skip:!app,timeout:90000},async t=>{
    const temp=mkdtempSync('/private/tmp/sc-staged-');
    t.after(()=>rmSync(temp,{recursive:true,force:true}));
    const original=join(app,'Contents/Resources');
    const expected=checkRuntime(original,project);
    const root=join(temp,'Test.app/Contents/Resources');
    cpSync(original,root,{recursive:true,verbatimSymlinks:true});
    assert.deepEqual(checkRuntime(root,project),expected);
    // Remove each real shipped resource, including the helper configuration.
    for (const name of Object.keys(expected.files)) {
        const file=join(root,name);
        renameSync(file,join(temp,'absent'));
        assert.throws(()=>checkRuntime(root,project),undefined,name);
        renameSync(join(temp,'absent'),file);
    }
    assert.deepEqual(checkRuntime(root,project),expected);
    // Redirect only this copy to a fresh checkout before importing its owner.
    const checkout=join(temp,'checkout'),backend=join(checkout,'Backend');
    for (const folder of ['Backend','DiagnosticsCollector'])
        cpSync(join(root,folder),join(checkout,folder),{recursive:true,verbatimSymlinks:true});
    assert.ok(!existsSync(join(backend,'private')));
    writeFileSync(join(root,'project-backend.txt'),backend);
    const load=name=>import(pathToFileURL(join(root,'DiagnosticsCollector',name+'.mjs')));
    const {Controller}=await load('controller');
    const {preflightBackend}=await load('launch');
    const library=directory(join(temp,'library'));
    const pairs=['default','iphone17'].map(id=>({id,name:id,
        john:randomUUID().toUpperCase(),mark:randomUUID().toUpperCase()}));
    writeFileSync(join(library,'simulator-pairs.json'),JSON.stringify(pairs),{mode:0o600});
    const controller=new Controller(library);
    const snapshots=new Map();
    let previous;
    for (const {id:enrollment} of pairs) {
        const p={...profile,enrollment};
        const plan=await preflightBackend(p);
        assert.equal(plan.terminal,true);
        assert.equal(plan.backend,backend);
        const folder=join(backend,'private',enrollment==='default'?'':'profiles/'+enrollment,'approval-v2');
        let members;
        await terminal(backend,enrollment,async()=>{
            members=await register(folder);
            await verify(members);
            if (previous) await post('directory',version,previous,401);
        });
        for (const file of ['state.json','setup-codes.json']) {
            const name=join(folder,file);
            snapshots.set(name,readFileSync(name));
        }
        await controller.act({...p,action:'startBackend'});
        const live=await controller.serviceStatus();
        try {
            assert.equal(live.build,expected.backend);
            assert.equal(live.approval,p.approval);
            assert.equal(live.enrollment,enrollment);
            assert.equal(live.media,'ws://127.0.0.1:7880');
            assert.equal(live.callRunning,false);
            await verify(members);
            if (previous) await post('directory',version,previous,401);
            previous=members[0].session;
            if (enrollment==='iphone17') {
                appendFileSync(join(root,'scripts/report.mjs'),'\n');
                await assert.rejects(controller.act({...p,action:'start'}),{safe:'controller-build-mismatch'});
            }
        } finally {
            await controller.act({action:'stopBackend',boot:live.boot});
        }
        for(const [path,bytes] of snapshots) assert.ok(readFileSync(path).equals(bytes),'enrollment changed');
    }
    assert.deepEqual(checkRuntime(original,project),expected);
});
