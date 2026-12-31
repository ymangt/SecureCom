import assert from 'node:assert/strict';
import {test} from 'node:test';
import {once} from 'node:events';
import {createServer} from 'node:net';
import {spawn} from 'node:child_process';
import {appendFileSync, chmodSync, copyFileSync, existsSync, mkdirSync, mkdtempSync,
    readFileSync, realpathSync, renameSync, rmSync, symlinkSync, writeFileSync} from 'node:fs';
import {dirname, join} from 'node:path';
import {tmpdir} from 'node:os';
import {setTimeout as delay} from 'node:timers/promises';
import {backendBuild} from '../Backend/diagnostics.mjs';
import {digest,id,local,localServer} from './private.mjs';

const project=join(import.meta.dirname,'..');
const backend=['start','media','server','approval-v3','call-relay','evidence','diagnostics','managed','phone-policy']
    .map(x=>'Backend/'+x+'.mjs').concat(['Backend/package.json','Backend/package-lock.json']);
const helpers=['collector','controller','launch','performance','private','publish','review']
    .map(x=>'DiagnosticsCollector/'+x+'.mjs')
    .concat(['scripts/diagnostics.mjs','scripts/performance.mjs','scripts/report.mjs','docs/reviewer.md']);
const fixture=(t)=>{
    const temp=realpathSync(mkdtempSync(join(tmpdir(),'sc-build-')));
    t.after(()=>rmSync(temp,{recursive:true,force:true}));
    const root=join(temp,'Example.app/Contents/Resources');
    mkdirSync(root,{recursive:true,mode:0o700});
    for (const file of [...backend,...helpers]) {
        mkdirSync(dirname(join(root,file)),{recursive:true,mode:0o700});
        copyFileSync(join(project,file),join(root,file));
    }
    writeFileSync(join(root,'node-path.txt'),process.execPath);
    writeFileSync(join(root,'project-backend.txt'),join(project,'Backend'));
    writeFileSync(join(root,'observer.json'),'{"disabled":true}');
    return root;
};

test('the backend identity covers all service modules, manifests and shared private transport',t=>{
    const root=fixture(t);
    const current=()=>backendBuild(join(root,'Backend'));
    const expected=backendBuild();
    assert.equal(current(),expected);
    for (const input of [...backend,'DiagnosticsCollector/private.mjs']) {
        const file=join(root,input);
        appendFileSync(file,'\n');
        assert.notEqual(current(),expected,input);
        copyFileSync(join(project,input),file);
        assert.equal(current(),expected);
    }
});

test('independent bundle inventory refuses each absent or substituted resource, links and extras',async t=>{
    const root=fixture(t);
    const {checkRuntime}=await import('../scripts/diagnostic-inventory.mjs');
    const verify=()=>checkRuntime(root,project);
    const recorded=verify();
    assert.equal(recorded.backend,backendBuild());
    for (const input of [...backend,...helpers,'observer.json','node-path.txt','project-backend.txt']) {
        const file=join(root,input), missing=join(root,'withheld');
        renameSync(file,missing);
        assert.throws(verify,undefined,'removed '+input);
        symlinkSync(missing,file);
        assert.throws(verify,undefined,'linked '+input);
        renameSync(missing,file);
        if (input.endsWith('.mjs') || input.endsWith('.md')) {
            appendFileSync(file,'\n');
            assert.throws(verify,undefined,'changed '+input);
            copyFileSync(join(project,input),file);
        }
    }
    assert.deepEqual(verify(),recorded);
    for (const extra of ['Backend/private','DiagnosticsCollector/extra.mjs','scripts/unknown.mjs','docs/hidden']) {
        const path=join(root,extra);
        writeFileSync(path,'');
        assert.throws(verify);
        rmSync(path);
    }
});

test('a packaged observer is explicitly disabled or pinned, with discovery restricted to source',async t=>{
    const root=fixture(t);
    const {observer}=await import('./performance.mjs');
    const path=join(root,'candidate'), policy=join(root,'observer.json');
    writeFileSync(path,'test binary',{mode:0o700});
    const sha=digest(readFileSync(path));
    assert.equal(observer(root,path),undefined);
    rmSync(policy);
    assert.throws(()=>observer(root,path),/observer-policy/);
    assert.equal(observer(project,path)?.path,path);
    for(const invalid of [{},{disabled:false},{disabled:true,path,sha},{path},{path,sha:'a'.repeat(64)}]) {
        writeFileSync(policy,JSON.stringify(invalid));
        assert.throws(()=>observer(root,path),/observer-policy/);
    }
    writeFileSync(policy,JSON.stringify({path,sha}));
    const pinned=observer(root,path);
    assert.equal(pinned.executable(),path);
    appendFileSync(path,'import changed');
    assert.throws(()=>pinned.executable(),/observer-policy/);
    writeFileSync(path,'test binary');
    chmodSync(path,0o600);
    assert.throws(()=>observer(root,path),/observer-policy/);
});

test('running helper retains its import identity, rejects new starts and still serves stop and recovery',async t=>{
    const root=fixture(t);
    // Use a short private socket path. No installed library or live service.
    const library=realpathSync(mkdtempSync(join(process.platform==='darwin'?'/private/tmp':tmpdir(),'sc-h-')));
    const file=join(root,'DiagnosticsCollector/controller.mjs');
    const controller=digest(readFileSync(file));
    const command=join(library,'controller.sock');
    const boot=id();
    let stops=0;
    const service=localServer(join(library,'approval.sock'),p=>{
        if (p.action==='shutdown' && p.boot===boot) { stops++; return {boot,drained:true}; }
        return {protocol:1,boot,canStop:true,ready:true,build:backendBuild(),phones:false};
    });
    await once(service,'listening');
    const options={cwd:root,env:{PATH:process.env.PATH,HOME:library,SC_LIBRARY:library}};
    const daemon=spawn(process.execPath,[file,'serve'],{...options,stdio:'ignore'});
    const exit=once(daemon,'exit');
    t.after(async()=>{
        if (daemon.exitCode===null) daemon.kill();
        await exit;
        service.close();
        rmSync(library,{recursive:true,force:true});
    });
    const cli=async input=>{
        const task=spawn(process.execPath,[file],options);
        const done=once(task,'exit');
        task.stdin.end(JSON.stringify(input));
        const parts=[];
        for await(const part of task.stdout) parts.push(part);
        assert.equal((await done)[0],0);
        return JSON.parse(Buffer.concat(parts));
    };
    const limit=performance.now()+5000;
    while (!existsSync(command)) {
        assert.ok(performance.now()<limit && daemon.exitCode===null);
        await delay(10);
    }
    const original=await local(command,{action:'status'});
    assert.match(original.controllerBuild,/^[a-f0-9]{64}$/);
    for (const path of helpers.filter(x=>!x.endsWith('/controller.mjs'))) {
        appendFileSync(join(root,path),'\n');
        assert.equal(digest(readFileSync(file)),controller);
        assert.equal((await local(command,{action:'status'})).controllerBuild,original.controllerBuild);
        assert.equal((await local(command,{action:'startBackend'})).error,'controller-build-mismatch',path);
        copyFileSync(join(project,path),join(root,path));
    }
    appendFileSync(join(root,'scripts/report.mjs'),'\n');
    for (const action of ['start','startBackend','launch','assign']) {
        assert.equal((await cli({action})).error,'controller-build-mismatch',action);
    }
    assert.equal((await cli({action:'recover',run:id()})).error,'unknown-run');
    assert.deepEqual(await cli({action:'stopBackend',boot}),{});
    assert.equal(stops,1);
    assert.equal((await cli({action:'status'})).controllerBuild,original.controllerBuild);
    copyFileSync(join(project,'scripts/report.mjs'),join(root,'scripts/report.mjs'));
    // A new CLI invocation reads the files again. Losing a service-only
    // input must block new starts without blocking the running owner's stop.
    renameSync(join(root,'Backend/call-relay.mjs'),join(root,'missing.mjs'));
    assert.equal((await cli({action:'startBackend',mode:'simulator',host:'127.0.0.1',
        port:18444,ports:[18787,17880,17882],approval:'http://127.0.0.1:18787'})).error,'backend-build-mismatch');
    assert.equal((await cli({action:'recover',run:id()})).error,'unknown-run');
    assert.deepEqual(await cli({action:'stopBackend',boot}),{});
    assert.equal(stops,2);
});

// A real subprocess can be alive after the first SIGTERM even though the
// approval listener has closed. Exercise the launcher and its private reply.
for (const [signals,outcome] of [[1,'graceful'],[2,'retry'],[Infinity,'forced and unconfirmed']]) {
    test(`shutdown of a local media process · ${outcome}`, {timeout:20000}, async t=>{
        const root=realpathSync(mkdtempSync(join(process.platform==='darwin'?'/private/tmp':tmpdir(),'sc-stop-')));
        t.after(()=>rmSync(root,{recursive:true,force:true}));
        const reservations=[createServer(),createServer(),createServer()];
        const ports=[];
        try {
            for (const server of reservations) {
                server.listen(0,'127.0.0.1');
                await once(server,'listening');
                ports.push(server.address().port);
            }
        } finally { for (const server of reservations) server.close(); }
        const binary=join(root,'media.mjs'), seen=join(root,'seen');
        writeFileSync(binary,`#!/usr/bin/env node
import {createServer} from 'node:http';
import {appendFileSync} from 'node:fs';
let count=0;
process.on('SIGTERM',()=>{
    appendFileSync(${JSON.stringify(seen)},'x');
    if (++count===${signals}) process.exit(0);
});
createServer((req,res)=>res.end()).listen(${ports[1]},'127.0.0.1');
setTimeout(()=>process.exit(2),9000); // Never leave a failed fixture running.
`,{mode:0o700});
        const child=spawn(process.execPath,[join(project,'Backend/start.mjs')],{stdio:'ignore',env:{
            PATH:dirname(process.execPath)+':'+process.env.PATH, SC_CONTROL:root, SC_MANAGED_BY_APP:'1',
            SC_SERVICE_DIR:join(root,'store'), SC_PORTS:ports.join(','), SECURECOM_LIVEKIT_BIN:binary
        }});
        const exited=once(child,'exit');
        try {
            const socket=join(root,'approval.sock'), limit=performance.now()+5000;
            let status;
            do {
                await delay(30);
                assert.ok(performance.now()<limit && child.exitCode===null,'temporary service not ready');
                status=await local(socket,{action:'status'},500).catch(()=>null);
            } while (!status?.ready);
            const result=await local(socket,{action:'shutdown',boot:status.boot},6000);
            assert.equal(result.boot,status.boot);
            assert.equal(result.drained,Number.isFinite(signals));
            assert.equal(readFileSync(seen,'utf8'),'x'.repeat(Math.min(2,signals)));
            assert.deepEqual(await Promise.race([exited,delay(1000,null,{ref:false})]),
                [Number.isFinite(signals)?0:1,null],'launcher still holds the child');
        } finally {
            if (child.exitCode===null && child.signalCode===null) child.kill();
            await exited;
        }
    });
}
