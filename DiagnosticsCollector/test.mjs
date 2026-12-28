import test from 'node:test';
import assert from 'node:assert/strict';
import { once } from 'node:events';
import { request } from 'node:https';
import { mkdtempSync, readFileSync, writeFileSync, readdirSync, symlinkSync, rmSync, statSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { Library, collector, identity, name } from './collector.mjs';
import { Controller } from './controller.mjs';
import { digest, directory, id, regular } from './private.mjs';
import { createServer } from 'node:net';
import { fileURLToPath } from 'node:url';
import { backendPlan, Launcher } from './launch.mjs';
import { matchOS, review } from './review.mjs';
import { merge, parse } from '../scripts/diagnostics.mjs';

const folder=t=>{
    const root=directory(mkdtempSync(join(tmpdir(),'sct-')));
    t.after(()=>rmSync(root,{recursive:true,force:true}));
    return root;
};
const profile={mode:'simulator',host:'127.0.0.1',destination:'https://127.0.0.1:18444',approval:'http://127.0.0.1:18787'};
const build='d'.repeat(64);
function raw(r,l,reason='remote') {
    return Buffer.from([{kind:'begin',mode:l.source==='N'?'node':'simulator',os:'27.2',build},
        {kind:'marker',mark:1},{kind:'end',drops:0,reason}].map((fields,i)=>JSON.stringify({
            run:r.run,epoch:l.epoch,source:l.source,v:1,wall:1700000000000+i*5,ms:i*5,seq:i+1,...fields
        })+'\n').join(''));
}
function send(server,tls,ticket,object,headers={}) {
    const file=Buffer.isBuffer(object);
    const bytes=file?object:Buffer.from(JSON.stringify(object));
    return new Promise((resolve,reject)=>{
        const req=request({host:profile.host,port:server.address().port,method:'POST',path:file?'/file':'/control',
            ca:tls.cert,agent:false,headers:{authorization:ticket.token,'x-run':ticket.run,'x-source':ticket.source,
            'x-launch':ticket.launch,'x-epoch':ticket.epoch,'content-length':bytes.length,'x-digest':digest(bytes),...headers}},
        res=>{let data='';res.on('data',chunk=>data+=chunk);res.on('end',()=>resolve(JSON.parse(data)));});
        req.on('error',reject);req.end(bytes);
    });
}
test('pinned TLS, durable stop replay, dropped receipt, duplicate, changed bytes and stale scopes',async t=>{
    const root=folder(t);
    let lib=new Library(root);
    const tls=identity(root,profile.host);
    const r=lib.create(profile,5), a=lib.reserve(r,'A'), b=lib.reserve(r,'B');
    const ticket=lib.issue(r,a), other=lib.issue(r,b);
    const open=async hooks=>{
        const wire=collector(lib,tls,profile.destination,hooks);
        wire.server.listen(0,profile.host);await once(wire.server,'listening');
        t.after(()=>wire.server.close());return wire;
    };
    const w=await open({dropReceipt:()=>true});
    const post=(x,h)=>send(w.server,tls,ticket,x,h);
    const health={v:1,state:'recording',seq:1,drops:0,mode:'simulator',build};
    assert.equal((await post(health,{authorization:other.token})).error,'unauthorized');
    assert.equal((await post(health,{'x-run':id()})).error,'unauthorized');
    assert.equal((await post(health,{'x-source':'B'})).error,'unauthorized');
    assert.equal((await post(health)).epoch,a.epoch);
    const bytes=raw(r,a);
    assert.ok((await post(bytes)).error);
    const poll=post(health);
    await new Promise(resolve=>setTimeout(resolve,40));
    const cmd=lib.stop(r);
    assert.equal(lib.stop(r),cmd);
    w.wake(r);
    assert.equal((await poll).command,cmd);
    assert.ok((await post({v:1,state:'ack',command:id()})).error);
    const ack={v:1,state:'ack',command:cmd};
    await post(ack);
    const sealed={...ack,state:'sealed',sha256:digest(bytes),bytes:bytes.length};
    await post(sealed);
    const h={'x-command':cmd};
    assert.equal((await post(bytes,{...h,'x-digest':'broken'})).error,'integrity');
    await assert.rejects(post(bytes,h));
    const original=a.receipt;
    assert.ok(original.clean);
    w.server.close();
    lib=new Library(root);
    const {server}=await open();
    const second=await send(server,tls,ticket,bytes,h);
    assert.deepEqual(second,original);
    assert.equal((await send(server,tls,ticket,raw(r,a,'expired'),h)).error,'conflict');
    assert.equal(readdirSync(join(lib.dir(r),'conflicts')).length,1);
    assert.equal(digest(regular(join(lib.dir(r),'accepted',name(a)))),original.sha256);
    const restored=lib.runs.get(r.run);
    const later=lib.issue(restored,restored.launches[1],true);
    assert.equal((await send(server,tls,other,health)).error,'unauthorized');
    assert.ok((await send(server,tls,later,health)).error);
    restored.launches[1].expires=0;
    assert.equal((await send(server,tls,later,ack)).error,'unauthorized');
});

test('privacy stop, recovery without recording, interrupted body, wrong epoch, stale command, canary',async t=>{
    const lib=new Library(folder(t)),tls=identity(lib.root,profile.host);
    const r=lib.create(profile,5),l=lib.reserve(r,'A'),ticket=lib.issue(r,l);
    const {server}=collector(lib,tls,profile.destination);
    server.listen(0,profile.host);await once(server,'listening');t.after(()=>server.close());
    await send(server,tls,ticket,{v:1,state:'withheld'});
    const old=lib.stop(r);
    const bytes=raw(r,l,'privacy');
    assert.ok((await send(server,tls,ticket,{v:1,state:'ack',command:old})).error);
    const recovery=lib.issue(r,l,true);
    const post=(x,h)=>send(server,tls,recovery,x,h);
    const seal=data=>post({v:1,state:'sealed',command:recovery.command,sha256:digest(data),bytes:data.length});
    const headers={'x-command':recovery.command};
    const secret=Buffer.from(bytes.toString().replace('"mark":1','"mark":1,"token":"FAKE-CREDENTIAL"'));
    await seal(secret);
    assert.equal((await post(secret,headers)).error,'malformed');
    const wrong=raw(r,{...l,epoch:id()});
    await seal(wrong);
    assert.equal((await post(wrong,headers)).error,'identity');
    assert.ok((await post({v:1,state:'sealed',command:recovery.command,sha256:digest(bytes),bytes:32000001})).error);
    await seal(bytes);
    await new Promise(resolve=>{
        const req=request({host:profile.host,port:server.address().port,path:'/file',method:'POST',ca:tls.cert,
            headers:{...headers,'x-launch':l.launch,'x-run':r.run,'x-source':'A','x-epoch':l.epoch,
                authorization:recovery.token,'content-length':bytes.length,'x-digest':digest(bytes)}});
        req.on('error',()=>{});req.once('close',resolve);
        req.write(bytes.subarray(0,20));setTimeout(()=>req.destroy(),30);
    });
    assert.equal(l.receipt,undefined);
    assert.equal((await post(bytes,headers)).bytes,bytes.length);
    assert.ok(!readFileSync(join(lib.dir(r),'run.json'),'utf8').includes('FAKE-CREDENTIAL'));
});
test('phone collection and private imports require separate permission, staging deletion preserves reports',async t=>{
    const c=new Controller(folder(t)),lib=c.lib;
    await assert.rejects(c.start({mode:'phone'}),/confirm-phone-consent/);
    const r=lib.create(profile,5),l=lib.reserve(r,'A');
    lib.stop(r);
    assert.throws(()=>review(lib,r,l,{action:'clip'}),/confirm-video-permission/);
    assert.throws(()=>review(lib,r,l,{action:'import'}),/confirm-log-permission/);
    const path=join(lib.root,'retained.ndjson');
    writeFileSync(path,raw(r,l,'privacy'),{mode:0o600});
    review(lib,r,l,{action:'import',authorized:true,path});
    assert.ok(l.manual && l.receipt);
    await c.publish(r);
    const report=join(lib.dir(r),r.revisions[0].out,'manifest.json');
    const before=digest(regular(report));
    const confirm=r.number+' '+r.run.slice(0,8);
    review(lib,r,l,{action:'delete',choice:'staging',confirm});
    assert.ok(r.retired && !r.deletionPending);
    assert.ok(!readdirSync(lib.dir(r)).includes('accepted'));
    assert.equal(digest(regular(report)),before);
    assert.ok(regular(path).length);
});

test('phone veto after sealing rejects transfer until fresh recovery',async t=>{
    const lib=new Library(folder(t)),tls=identity(lib.root,profile.host);
    const r=lib.create(profile,5),l=lib.reserve(r,'A'),ticket=lib.issue(r,l);
    const {server}=collector(lib,tls,profile.destination);
    server.listen(0,profile.host);await once(server,'listening');t.after(()=>server.close());
    const command=lib.stop(r),bytes=raw(r,l,'remote');
    const post=(x,h)=>send(server,tls,ticket,x,h);
    await post({v:1,state:'ack',command});
    await post({v:1,state:'sealed',command,sha256:digest(bytes),bytes:bytes.length});
    assert.ok(l.sealed);
    await post({v:1,state:'withheld'});
    assert.equal((await post(bytes,{'x-command':command})).error,'not-sealed');
    assert.ok(l.withheld && !l.receipt);
});

test('controller inventory, isolated revisions, reviewed handoff, deletion and old report immutability',async t=>{
    const root=folder(t), c=new Controller(root),lib=c.lib;
    const r=lib.create(profile,5,'FAKE-CREDENTIAL');
    const launches=['A','B','N'].map(s=>lib.reserve(r,s));
    lib.stop(r);await c.publish(r);
    assert.equal(r.revisions[0].coverage,'unusable');
    assert.throws(()=>regular(join(lib.dir(r),'review-001','timeline.txt')));
    for (const l of launches) {
        if (l.source==='N') l.epoch=id();
        const bytes=Buffer.from(raw(r,l).toString().replace('"kind":"marker","mark":1','"kind":"binding","slot":1'));
        lib.admit(r,l,bytes,{bytes:bytes.length,sha256:digest(bytes)});
        await c.publish(r);
    }
    assert.deepEqual(r.revisions.map(v=>v.coverage),['unusable','partial','partial','complete']);
    await c.publish(r);
    assert.equal(r.revisions.length,4);
    const rev=r.revisions.at(-1);
    const dir=join(lib.dir(r),rev.out);
    const select={run:r.run,revision:4};
    await assert.rejects(c.act({...select,action:'handoff'}));
    await c.act({...select,action:'reviewed'});
    const handoff=await c.act({...select,action:'handoff'});
    const html=regular(join(dir,'Report.html')).toString();
    assert.equal(html.match(/<section /g).length,10);
    for (const [,link] of html.matchAll(/href="([^"#]+)"/g)) assert.ok(handoff.names.includes(link));
    for (const path of handoff.names) {
        const file=join(dir,path);
        assert.equal(statSync(file).mode & 0o077,0);
        assert.ok(!regular(file).includes('FAKE-CREDENTIAL'));
    }
    assert.equal(digest(regular(join(lib.dir(r),'review-001','manifest.json'))),r.revisions[0].digest);
    const symlink=join(root,'link');
    symlinkSync(join(dir,'Report.md'),symlink);
    assert.throws(()=>regular(symlink));
    writeFileSync(join(dir,'Report.md'),'changed');
    await assert.rejects(c.act({...select,action:'handoff'}));
    await assert.rejects(c.act({...select,action:'delete',choice:'revision',confirm:'wrong'}));
    await c.act({...select,action:'delete',choice:'revision',confirm:r.number+' '+r.run.slice(0,8)});
    assert.equal(readdirSync(lib.dir(r)).filter(n=>n.startsWith('review-')).length,3);
    assert.equal(new Library(root).create(profile,5).number,2);
});

test('signed adapter checks pairing, executable and process before copy, never terminates or passes secrets',async t=>{
    const key='00000000-0000-0000-0000-000000000012',commands=[];
    let running=false;
    const adapter=new Launcher(folder(t),async (...args)=>{
        commands.push(args);
        const result=args.includes('list') ? {devices:[{identifier:key,hardwareProperties:{deviceType:'iPhone'},
            connectionProperties:{pairingState:'paired'},deviceProperties:{developerModeStatus:'enabled'}}]} :
            args.includes('apps') ? {apps:[{bundleIdentifier:'com.ymangt.SecureCom'}]} :
            args.includes('processes') ? {runningProcesses:running?[{executable:'/SecureCom.app/SecureCom'}]:[]} :
            {process:{processIdentifier:123}};
        return JSON.stringify({info:{outcome:'success'},result});
    });
    const ticket={launch:id(),token:'FAKE-CREDENTIAL'};
    await adapter.provision('phone',key,ticket,'launch');
    assert.ok(commands.some(x=>x.includes('appDataContainer')));
    const launch=commands.find(x=>x.includes('launch'));
    assert.deepEqual(launch.slice(launch.indexOf('--')),['--','com.ymangt.SecureCom','--sc-managed',ticket.launch]);
    assert.ok(!JSON.stringify(commands).includes(ticket.token));
    await assert.rejects(adapter.provision('phone',key,ticket,'launch',()=>false),/authorization-ended/);
    running=true;
    await assert.rejects(adapter.provision('phone',key,ticket,'launch'),/already-running/);
    await adapter.provision('phone',key,ticket,'attach');
    assert.equal(commands.filter(x=>x.includes('launch')).length,1);
    await assert.rejects(adapter.check('phone','../bad'));
});
test('timing segments, missing launch, duplicate keys, frame residuals and synthetic OS reports',()=>{
    const r={run:id()},l={source:'A',epoch:id()};
    const events=parse(raw(r,l).toString(),[]);
    const [begin,marker,end]=events;
    const file=[begin,marker,{...marker,seq:3,ms:20,mark:2},{...marker,seq:4,ms:30,mark:3},{...end,seq:5,ms:35}];
    const encode=rows=>rows.map(e=>JSON.stringify(e)+'\n').join('');
    const frames=[0,15,25].map((ptsMs,i)=>({ref:'A/'+l.epoch.slice(0,10)+'/'+(i+2),segment:1,ptsMs,frameMs:10}));
    assert.equal(merge([encode(file)],{frames}).analysis.offsets[1].alignment,'supported');
    assert.throws(()=>parse(encode(file).replace('"v":1','"v":0,"v":1'),[]));
    const timestamp=new Date(marker.wall).toISOString();
    const os=JSON.stringify({bug_type:'298',timestamp,processes:[{name:'SecureCom',reason:'highwater'}]});
    assert.equal(matchOS(os,[file],'A').match,'unconfirmed association');
    assert.throws(()=>matchOS(os,[file],'N'));
    const slice=id();
    const crash=JSON.stringify({bug_type:'309',timestamp,slice_uuid:slice,app_name:'SecureCom'})+'\n{}';
    assert.equal(matchOS(crash,[[{...begin,imageUUID:slice},end]],'A').match,'matched process, build and time');
    const sparse=frames.map(x=>({...x,frameMs:2100}));
    assert.equal(merge([encode(file)],{frames:sparse}).analysis.offsets[1].alignment,'unconfirmed');
    const req='1'.repeat(24),route='state';
    const A=encode([begin,{...marker,kind:'send',mark:undefined,req,route},
        {...marker,seq:3,ms:10,kind:'response',req,route,status:200,mark:undefined},
        {...marker,seq:4,ms:11,kind:'scene',reason:'background',mark:undefined},
        {...marker,seq:5,ms:12,kind:'scene',reason:'active',mark:undefined}]);
    const N=encode([begin,{...marker,kind:'receipt',op:1,label:'A',req,route,link:'linked'},
        {...marker,seq:3,ms:6,kind:'reply',op:1,req,route,status:200}].map(e=>({...e,epoch:'e'.repeat(32),source:'N',mode:e.mode?'node':undefined,mark:undefined})));
    const order=merge([A,N]).analysis.order;
    assert.ok(order.find(x=>x.ref.endsWith('/2') && x.ref.startsWith('A/')).aligned);
    assert.equal(order.find(x=>x.ref.endsWith('/5')).aligned,undefined);
});

test('byte and launch capacity limits apply before admitting a new epoch',t=>{
    const lib=new Library(folder(t)),r=lib.create(profile,5);
    const [a,b]=['A','B'].map(s=>lib.reserve(r,s));
    for(let i=2;i<64;i++) lib.reserve(r,'A');
    assert.throws(()=>lib.reserve(r,'B'));
    function large(l) {
        const [start,m,end]=parse(raw(r,l).toString(),[]);
        return Buffer.from(Array.from({length:16000},(_,i)=>{
            const event=i===0?start:i===15999?end:m;
            return JSON.stringify({...event,seq:i+1,ms:i,wall:start.wall+i}).padEnd(1999)+'\n';
        }).join(''));
    }
    const admit=l=>{
        const data=large(l);
        return lib.admit(r,l,data,{bytes:data.length,sha256:digest(data)});
    };
    assert.equal(admit(a).bytes,32000000);
    assert.throws(()=>admit(b),/capacity/);
    assert.equal(b.receipt,undefined);
});

test('a conflicting decoded result cannot certify peer observation and a lost receipt removes attribution',()=>{
    const original=['A','B','N'].map(s=>readFileSync(new URL('../docs/diagnostic-example/'+s+'.ndjson',import.meta.url),'utf8'));
    const clean=merge(original);
    assert.equal(clean.analysis.effects.length,1);
    assert.equal(clean.analysis.approvals[0].authority,'accepted');
    const edit=(source,fn)=>original.map(input=>input.trim().split('\n').map(JSON.parse).flatMap(e=>{
        const row=e.source===source ? fn(e) : e;
        return row ? [JSON.stringify(row)+'\n'] : [];
    }).join(''));
    const changed=merge(edit('B',e=>e.kind==='decoded'?{...e,peerRequired:'invalid'}:e));
    assert.equal(changed.analysis.effects.length,0);
    assert.ok(changed.manifest.warnings.some(w=>w.includes('conflicting snapshot')));
    const lost=merge(edit('N',e=>e.kind==='receipt' && e.route==='approve'?null:e));
    assert.equal(lost.analysis.approvals[0].authority,'unknown');
    const mismatch=merge(edit('N',e=>e.kind==='decision'?{...e,label:'B'}:e));
    assert.equal(mismatch.analysis.approvals[0].authority,'unknown');
});

test('an unavailable backend leaves an unclean, recoverable epoch separate from its replacement',async t=>{
    const c=new Controller(folder(t)),lib=c.lib;
    const r=lib.create(profile,5);
    const first=lib.reserve(r,'N'),second=lib.reserve(r,'N');
    first.epoch=id();second.epoch=id();
    const folderPath=directory(join(lib.dir(r),'node'));
    const bytes=raw(r,first).toString().split('\n').slice(0,2).join('\n')+'\n{"v":';
    writeFileSync(join(folderPath,name(first)),bytes,{mode:0o600});
    c.serviceExit(r,first);
    lib.stop(r);
    await c.recover(r,first);
    const fresh=raw(r,second);
    lib.admit(r,second,fresh,{sha256:digest(fresh),bytes:fresh.length});
    await c.publish(r);
    assert.equal(first.receipt.clean,false);
    assert.equal(second.receipt.clean,true);
    assert.equal(r.revisions[0].coverage,'partial');
    const path=join(lib.dir(r),'review-001');
    assert.ok(regular(join(path,'Report.md')).includes('Multiple backend'));
    assert.equal(regular(join(path,name(first))).toString().trim().split('\n').length,2);
    assert.equal(regular(join(folderPath,name(first))).toString(),bytes);
});

test('backend controls reject unsafe profiles and stale shutdown requests',async t=>{
    const controller=new Controller(folder(t));
    const profile={mode:'simulator',ports:[22787,22880,22882],port:22444,approval:'http://127.0.0.1:22787'};
    await assert.rejects(controller.act({...profile,action:'startBackend',approval:'https://example.org'}),/approval-origin/);
    await assert.rejects(controller.act({...profile,action:'startBackend',ports:[22787,22787,22882]}),/invalid-ports/);
    await assert.rejects(controller.act({action:'stopBackend',boot:id()}),/backend-changed/);
    for (const host of [undefined,'0.0.0.0','127.0.0.1','203.0.113.1']) {
        await assert.rejects(controller.act({...profile,mode:'phone',host,action:'startBackend',
            approval:'https://calls.example.test:22787'}),/private-phone-address/);
    }
    const phone={protocol:1,phones:true,ready:true,boot:id(),port:8788,canStop:false};
    controller.serviceStatus=async()=>phone;
    await assert.rejects(controller.act({action:'stopBackend',boot:phone.boot}),/backend-changed/);
    await assert.rejects(controller.start({...profile,host:'127.0.0.1',minutes:1,together:true}),/different-backend/);
    assert.equal(controller.lib.runs.size,0);
});

test('blind lab accepts only the recorded private simulator fixture', {skip:process.platform!=='darwin'},t=>{
    const root=directory(mkdtempSync('/private/tmp/sct-'));
    t.after(()=>rmSync(root,{recursive:true,force:true}));
    const c=new Controller(root);
    const p={...profile,ports:[18787,17880,17882]};
    const live={port:18787,phones:false,build};
    const reject=(p,live)=>assert.throws(()=>c.checkAttachment(p,live),/backend-build-mismatch/);
    reject(p,live);
    const record=join(root,'fixture-build.json');
    writeFileSync(record,JSON.stringify({baseline:c.build,build}));
    c.checkAttachment(p,live);
    reject({...p,variant:'standard'},live);
    reject({...p,mode:'phone'},live);
    reject({...p,ports:[8787,7880,7882]},live);
    reject(p,{...live,build:'e'.repeat(64)});
    writeFileSync(record,JSON.stringify({baseline:'old',build}));
    reject(p,live);
});

test('managed tests reject a stale backend before preparing installations',async t=>{
    const c=new Controller(folder(t));
    const p={mode:'simulator',ports:[8787,7880,7882],port:18444,approval:'http://127.0.0.1:8787',
        host:'127.0.0.1',minutes:1,together:true,deviceHub:true,variant:'standard',A:'first',B:'second'};
    c.serviceStatus=async()=>({protocol:1,ready:true,phones:false,port:8787,approval:p.approval,media:'ws://127.0.0.1:7880',build:'stale'});
    await assert.rejects(c.start(p),/backend-build-mismatch/);
    assert.equal(c.lib.runs.size,0);
});

test('managed simulator attachment checks both origins and enrollment independently',async t=>{
    const c=new Controller(folder(t));
    t.after(()=>{ for(const {server} of c.listeners.values()) server.close(); });
    const p={mode:'simulator',host:'127.0.0.1',ports:[22787,22880,22882],port:22444,
        approval:'http://127.0.0.1:22787',together:true,minutes:1};
    const active={protocol:1,ready:true,port:22787,phones:false,approval:p.approval,
        media:'ws://127.0.0.1:22880',enrollment:'default',build:c.build};
    for(const change of [{port:undefined},{approval:undefined},{approval:'http://127.0.0.1:8787'},
        {media:undefined},{media:'ws://127.0.0.1:7880'},{media:'wss://remote.example'},{enrollment:'iphone17'}]) {
        c.serviceStatus=async()=>({...active,...change});
        await assert.rejects(c.start(p),/different-backend-running/);
        await assert.rejects(c.start({...p,together:false}),/different-backend-running/);
        assert.equal(c.lib.runs.size,0);
    }
    c.serviceStatus=async()=>active;
    const run=await c.start({...p,together:false});
    c.serviceStatus=async()=>({...active,media:'ws://127.0.0.1:23001'});
    await assert.rejects(c.act({action:'launch',run:run.run,source:'A'}),/different-backend-running/);
    assert.equal(run.launches.length,0);
});

test('simulator defaults run the npm start entry point and never override its media ports',()=>{
    const p={mode:'simulator',ports:[8787,7880,7882]};
    const plan=backendPlan(p);
    assert.equal(plan.terminal,true);
    assert.equal(plan.backend,fileURLToPath(new URL('../Backend/',import.meta.url)));
    assert.equal(JSON.parse(readFileSync(join(plan.backend,'package.json'))).scripts.start,'bash ../scripts/node.sh start.mjs');
    assert.throws(()=>backendPlan({...p,ports:[8787,17880,17882]}),/invalid-ports/);
    assert.equal(backendPlan({...p,ports:[18787,17880,17882]}).terminal,false);
    assert.equal(backendPlan({mode:'phone',ports:[8788,7880,7882]}).terminal,false);
});

test('Terminal already listening prevents duplicate starts and launching a partial test',
    {skip:process.env.SC_BACKEND_TEST!=='1'},async t=>{
    const c=new Controller(folder(t));
    const p={mode:'simulator',ports:[8787,7880,7882],port:18444,host:'127.0.0.1',
        approval:'http://127.0.0.1:8787',minutes:1,together:true};
    const server=createServer();
    try {
        server.listen(8787,'127.0.0.1');
        await once(server,'listening');
        t.after(()=>server.close());
    } catch (error) { if (error.code!=='EADDRINUSE') throw error; }
    await assert.rejects(c.act({...p,action:'startBackend'}),{safe:'port-busy'});
    await assert.rejects(c.start(p),{safe:'port-busy'});
    assert.equal(c.lib.runs.size,0);
});

test('real simulator backend starts alone, joins a test, survives test stop, and drains on request',
    {skip:process.env.SC_BACKEND_TEST!=='1',timeout:45000},async t=>{
    const c=new Controller(folder(t));
    const p={mode:'simulator',host:'127.0.0.1',ports:[22787,22880,22882],port:22444,
        approval:'http://127.0.0.1:22787',minutes:2,together:true};
    const status=()=>c.act({action:'status'});
    const start=()=>c.act({...p,action:'startBackend'});
    const stop=boot=>c.act({action:'stopBackend',boot});
    t.after(async()=>{
        const s=await status();
        if (s.serviceBoot) await stop(s.serviceBoot);
        for (const {server} of c.listeners.values()) server.close();
    });
    await start();
    const initial=await status();
    assert.equal(initial.ready,true);
    assert.equal(initial.serviceMode,'simulator');
    assert.equal(initial.serviceApproval,p.approval);
    assert.equal(initial.serviceMedia,'ws://127.0.0.1:22880');
    assert.equal(initial.serviceRecording,false);
    assert.equal(initial.runs.length,0);
    await assert.rejects(start(),/already-running/);
    await assert.rejects(stop(id()),/backend-changed/);
    const r=await c.start(p);
    assert.equal(r.launches.length,1);
    assert.equal(r.launches[0].attach,true);
    assert.equal(r.launches[0].boot,initial.serviceBoot);
    await c.stop(r);
    assert.ok(r.launches[0].receipt.clean);
    assert.equal((await status()).ready,true);
    await stop(initial.serviceBoot);
    assert.equal((await status()).ready,false);
    await start();
    await assert.rejects(stop(initial.serviceBoot),/backend-changed/);
    const active=await c.start(p);
    await stop((await status()).serviceBoot);
    assert.equal(active.stop,undefined);
    assert.equal(active.launches[0].earlyStop,true);
    assert.ok(active.launches[0].receipt.clean);
    await c.stop(active);
    await c.publish(active);
    assert.equal(active.revisions[0].coverage,'partial');
    assert.equal((await status()).ready,false);
});

test('Device Hub discovery labels each iPhone runtime and boots only selected, stopped devices',async t=>{
    const a='00000000-0000-0000-0000-000000000012', b='00000000-0000-0000-0000-000000000013';
    const phone={name:'iPhone 17 Pro Max A',deviceTypeIdentifier:'com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro-Max'};
    const commands=[];
    let inventories=0;
    const launcher=new Launcher(folder(t),async(...args)=>{
        if (args[1]==='list') inventories++;
        if (args[1]==='list') return JSON.stringify({devices:{'com.apple.CoreSimulator.SimRuntime.iOS-27-2':[
            {...phone,udid:a,state:'Shutdown'}, {...phone,name:'iPhone 17 Pro Max B',udid:b,state:'Booted'},
            {name:'iPad',udid:'00000000-0000-0000-0000-000000000014',deviceTypeIdentifier:'com.apple.CoreSimulator.SimDeviceType.iPad'}
        ]}});
        commands.push(args);
    });
    const rows=await launcher.devices('simulator');
    assert.deepEqual(rows.map(d=>[d.id,d.os]),[[a,'27.2'],[b,'27.2']]);
    const [cold,ready]=await Promise.all([launcher.boot(a),launcher.boot(b)]);
    assert.equal(cold,undefined);
    assert.equal(ready.id,b);
    assert.equal(inventories,2);
    await launcher.devices('simulator');
    assert.equal(inventories,3);
    await assert.rejects(launcher.boot('booted'),/select-device/);
    assert.deepEqual(commands,[['simctl','bootstatus',a,'-b']]);
});

test('Device Hub launch waits for backend and offers attach for already running SecureCom',async t=>{
    const c=new Controller(folder(t)), calls=[];
    const p={...profile,port:18444,ports:[18787,17880,17882],deviceHub:true,together:true,minutes:1,A:'first',B:'second'};
    c.listen=async()=>({pin:'stub'});
    c.serviceStatus=async()=>null;
    c.startService=async()=>{ throw Object.assign(new Error(),{safe:'backend-unavailable'}); };
    c.adapter.boot=async key=>{calls.push(key);};
    const unavailable=await c.start(p);
    assert.deepEqual(calls,[]);
    assert.equal(unavailable.launches[0].error,'backend-unavailable');
    await c.stop(unavailable);
    const launch=c.launch.bind(c);
    c.launch=async(r,source,attach)=>{
        if(source!=='N') return launch(r,source,attach);
        await Promise.resolve();
        calls.push('backend');
        c.lib.reserve(r,'N').build=build;
    };
    c.adapter.check=async(_,key)=>({debug:true,running:key==='first'});
    c.adapter.provision=async(_,key,ticket,action)=>{
        calls.push([key,action]);
        return {build};
    };
    const run=await c.start(p);
    assert.equal(calls[0],'backend');
    assert.deepEqual(calls.slice(-2),[['first','foreground'],['second','launch']]);
    assert.equal(run.launches.find(l=>l.source==='A').attach,true);
    for (const l of run.launches.filter(l=>l.source!=='N')) {
        const [stage]=l.timings;
        assert.ok(stage.bootReadyMs<=stage.checkedMs && stage.checkedMs<=stage.launchMs);
    }
    assert.deepEqual(c.snapshot(null).runs[0].simulators,['first','second']);
});

test('enrollment selection rejects mixed pairs, stale services and staged assignments',async t=>{
    const root=folder(t);
    const ids=[1,2,3,4].map(n=>'00000000-0000-0000-0000-00000000000'+n);
    const pairs=[{id:'default',name:'Original',john:ids[0],mark:ids[1]},
        {id:'iphone17',name:'Second',john:ids[2],mark:ids[3]}];
    writeFileSync(join(root,'simulator-pairs.json'),JSON.stringify(pairs));
    const c=new Controller(root);
    const p={mode:'simulator',approval:'http://127.0.0.1:8787',host:'127.0.0.1',port:18444,
        ports:[8787,7880,7882],enrollment:'iphone17',A:ids[2],B:ids[3],minutes:2,together:true};
    assert.equal(c.enrollment({...p,A:ids[3],B:ids[2]}),'iphone17');
    assert.equal(c.enrollment({...p,A:ids[0],B:ids[1],enrollment:undefined}),'default');
    await assert.rejects(c.start({...p,A:ids[0]}),/wrong-enrollment/);
    await assert.rejects(c.start({...p,enrollment:'../default'}),/invalid-enrollment/);
    assert.throws(()=>c.enrollment({...p,mode:'phone'}),/invalid-enrollment/);
    c.serviceStatus=async()=>({protocol:1,ready:true,phones:false,port:8787,enrollment:'default'});
    await assert.rejects(c.start(p),/different-backend-running/);
    await assert.rejects(c.start({...p,together:false}),/different-backend-running/);
    assert.equal(c.lib.runs.size,0);
    const r=c.lib.create({...p,B:''},2);
    c.adapter.devices=async()=>ids.map(id=>({id}));
    await assert.rejects(c.act({action:'assign',run:r.run,source:'B',key:ids[1]}),/wrong-enrollment/);
    assert.equal(r.profile.B,'');
    await c.act({action:'assign',run:r.run,source:'B',key:ids[3]});
    assert.equal(r.profile.B,ids[3]);
    const s=await c.act({action:'status'});
    assert.equal(s.serviceEnrollment,'default');
    assert.equal(s.runs[0].enrollment,'iphone17');
    assert.deepEqual(s.pairs,pairs);
    writeFileSync(join(root,'simulator-pairs.json'),JSON.stringify([pairs[0],{...pairs[1],mark:ids[0]}]));
    assert.throws(()=>new Controller(root),/invalid-pairs/);
});

test('a confirmed simulator exit superseded by a closed launch cannot keep the call live',async t=>{
    const c=new Controller(folder(t)),lib=c.lib;
    const r=lib.create(profile,5);
    const prior=lib.reserve(r,'B'),next=lib.reserve(r,'B');
    const call='a'.repeat(24);
    const data=Buffer.from(raw(r,prior).toString().split('\n').slice(0,2).join('\n')
        .replace('"kind":"marker","mark":1','"kind":"applied","call":"'+call+'","ended":false')+'\n');
    prior.interrupted=true;
    lib.admit(r,prior,data,{bytes:data.length,sha256:digest(data)});
    const later=Buffer.from(raw(r,next).toString()
        .replace('"kind":"marker","mark":1','"kind":"applied","call":"'+call+'","ended":true'));
    lib.admit(r,next,later,{bytes:later.length,sha256:digest(later)});
    lib.stop(r);
    await c.publish(r);
    assert.equal(r.revisions.at(-1).live,true);
    prior.exit=r.stop.at;
    await c.publish(r);
    assert.equal(r.revisions.at(-1).coverage,'partial');
    assert.equal(r.revisions.at(-1).live,false);
});

test('Mac observations discard private text and reject other processes',async()=>{
    const {classify,cpuMillis}=await import('./performance.mjs');
    const tree=[{type:'Application',pid:103,children:[
        {AXLabel:'Start call with Mark',enabled:false},
        {AXLabel:'sensitive test text',AXValue:'Live · mic on, receiving audio'},
        {AXLabel:'Hang Up'}]}];
    assert.deepEqual(classify(tree,103),['active']);
    for (const AXLabel of ['Receiving audio','Mic on · Receiving audio','Mic on · Confirming recovery',
        'Waiting for Mark','Mic on · Checking incoming audio','Starting microphone…','Stopping microphone…','Live']) {
        assert(!classify([{type:'Application',pid:103,children:[{AXLabel}]}],103).includes('live'));
    }
    for (const peer of ['John','Mark']) {
        tree[0].children[1]={AXLabel:'Live with '+peer,AXUniqueId:'call-heading'};
        assert.deepEqual(classify(tree,103),['active','live']);
        tree[0].children[1].AXUniqueId='call-audio-status';
        assert.deepEqual(classify(tree,103),['active']);
    }
    assert.deepEqual(classify(tree,105),['away']);
    for (const AXLabel of ['Cancel','Withdraw','Cancel call']) {
        assert.deepEqual(classify([{type:'Application',pid:1,children:[{AXLabel}]}],1),['active']);
    }
    assert.equal(cpuMillis('1:00.25'),60250);
    assert.equal(cpuMillis('bad'),undefined);
});

test('retired simulator builds cannot start, retry, attach or relaunch, but remain reviewable',async t=>{
    const {prepare,variants}=await import('./performance.mjs');
    assert.deepEqual(variants,['standard','instrumented','developer']);
    const root=folder(t), c=new Controller(root);
    const p={...profile,approval:'http://127.0.0.1:8787',port:18444,ports:[8787,7880,7882],
        minutes:5,together:true,A:'one',B:'two',deviceHub:true,variant:'optimizedDeveloper',image:build};
    c.serviceStatus=async()=>assert.fail('must reject before preflight');
    for (const variant of [p.variant,'unknown','',false]) {
        await assert.rejects(c.act({...p,action:'start',variant}),/invalid-variant/);
        await assert.rejects(prepare({}, {...p,variant}),/invalid-variant/);
    }
    assert.equal(c.lib.runs.size,0);
    // Model an earlier helper exiting with one retry queued and a log already collected.
    const old=c.lib.create({...p,B:undefined},5), a=c.lib.reserve(old,'A');
    const bytes=raw(old,a);
    c.lib.admit(old,a,bytes,{bytes:bytes.length,sha256:digest(bytes)});
    const queued=c.lib.reserve(old,'A');
    queued.error='waiting-for-device';
    queued.at-=15000;
    c.lib.save(old,queued,'launch-unconfirmed');
    const restored=new Controller(root);
    const r=restored.lib.runs.get(old.run);
    restored.serviceStatus=c.serviceStatus;
    restored.adapter={devices:async()=>assert.fail('must reject before discovery')};
    const before=structuredClone(r);
    await assert.rejects(restored.launch(r,'A',false),/invalid-variant/);
    for (const request of [{action:'assign',source:'B',key:'two'}, {action:'launch',source:'N'},
        {action:'launch',source:'A',attach:true}, {action:'launch',source:'A',recoverInterrupted:true}]) {
        await assert.rejects(restored.act({run:r.run,...request}),/invalid-variant/);
    }
    await restored.tick();
    assert.deepEqual(r,before);
    assert.equal(restored.snapshot(null).runs[0].variant,p.variant);
    await restored.act({action:'stop',run:r.run});
    await restored.publish(r);
    assert.equal(r.publishError,false);
    assert.equal(r.revisions.length,1);
    const out=join(restored.lib.dir(r),r.revisions[0].out);
    const manifest=regular(join(out,'manifest.json'));
    assert.equal(digest(manifest),r.revisions[0].digest);
    assert.equal(JSON.parse(manifest).configuration.variant,p.variant);
    assert.deepEqual(regular(join(out,name(a))),bytes);
});

test('installed Debug sessions reject Release images before issuing a phone ticket',async t=>{
    const c=new Controller(folder(t));
    const r=c.lib.create({...profile,deviceHub:true,A:'one',B:'two'},1);
    c.adapter.boot=async()=>({id:'one'});
    for (const debug of [false,undefined]) {
        c.adapter.check=async()=>({build,running:true,debug});
        await c.launch(r,'A',true);
        assert.equal(r.launches.at(-1).error,'install-debug');
        assert.equal(r.launches.at(-1).tokenHash,undefined);
        await assert.rejects(c.adapter.provision('simulator','one',{},'attach'),/install-debug/);
    }
});

test('standard launch uses no managed arguments and creates no phone transfer ticket',async t=>{
    const c=new Controller(folder(t));
    const r=c.lib.create({...profile,deviceHub:true,variant:'standard',image:build,A:'one',B:'two'},1);
    const commands=[];
    c.adapter={
        boot:async()=>({id:'one'}),
        check:async()=>({build,running:false}),
        run:async (...args)=>{commands.push(args);return 'com.ymangt.SecureCom: 123';}
    };
    await c.launch(r,'A',false);
    assert.deepEqual(commands,[['simctl','launch','one','com.ymangt.SecureCom']]);
    assert.equal(r.launches[0].external,true);
    assert.equal(r.launches[0].tokenHash,undefined);
    c.adapter.check=async()=>({build:'1'.repeat(64),running:false});
    await c.launch(r,'B',false);
    assert.equal(r.launches[1].error,'install-mismatch');
    assert.equal(commands.length,1);
});

test('performance rows require call identity, clock alignment and matching observation window', async()=>{
    const {performanceRows}=await import('../scripts/performance.mjs');
    const make=(kind,ms,extra)=>({kind,ms,wall:1000+ms,source:'N',call:'one',epoch:'server',...extra});
    const files=[[make('created',10),make('receipt',11,{op:3}),make('approved',15,{granted:true,op:3}),make('revoked',100)],
        [make('applied',18,{source:'A',epoch:'phone',seq:1,granted:true})]];
    const data={stop:1300,segments:[{source:'A',start:1000,samples:[
        {states:['live'],request:1010,until:1018},{states:['live'],request:1040,until:1050},
        {states:['ready'],request:1200,until:1210}]}]};
    const position={ref:'A/phone/1',aligned:{server:'server',low:17,high:20}};
    const metric=label=>performanceRows({files,analysis:{order:[position],rejected:[]}},data)
        .find(m=>m.label.endsWith(label));
    assert.equal(metric('on backend').a,'4 ms');
    assert.equal(metric('observed Live').a,'35 ms');
    assert.equal(metric('observed idle').a,'110 ms');
    assert.equal(metric('grant to app state').a,'2–5 ms');
    assert.equal(metric('grant to app state').b,undefined);
    position.aligned.server='other';
    assert.equal(metric('grant to app state').a,undefined);
});

test('CPU windows interpolate one launch and reject gaps, resets, loss and extrapolation',async()=>{
    const {windowCPU}=await import('../scripts/performance.mjs');
    const samples=[0,1,2,3].map(i=>({at:i*1000,cpuMs:i*100}));
    assert.equal(windowCPU([{samples}],500,2750),225);
    assert.equal(windowCPU([{samples}],0,3500),undefined);
    assert.equal(windowCPU([{samples,processLost:2000}],0,2500),undefined);
    assert.equal(windowCPU([{samples:[samples[0],samples[3]]}],500,2500),undefined);
    assert.equal(windowCPU([{samples:samples.slice(0,2)},{samples:samples.slice(2)}],500,2500),undefined);
    samples[2].cpuMs=5;
    assert.equal(windowCPU([{samples}],500,2750),undefined);
});

test('a pause cannot be counted as Live or an open microphone',async()=>{
    const {classify}=await import('./performance.mjs');
    assert.deepEqual(classify([{type:'Application',pid:1,children:[
        {AXLabel:'Mic off · Waiting for peer audio'},{AXLabel:'Hang Up'}]}],1),['active','paused']);
});

test('rejoin time is anchored to the returning participant and excludes the operator wait',async()=>{
    const {performanceRows}=await import('../scripts/performance.mjs');
    const make=(kind,wall,extra)=>({kind,wall,ms:wall,source:'N',call:'one',epoch:'server',...extra});
    const auth=make('auth',9041,{op:3,slot:2});
    const files=[[make('created',10),make('approved',15,{granted:true}),make('receipt',9040,{op:3}),
        auth,make('tokenIssue',9050,{op:3,reason:'success'}),make('revoked',13000)]];
    const seen=(request,state)=>({request,until:request+10,states:[state]});
    const data={stop:14000,segments:[
        {source:'A',start:0,samples:[seen(200,'live'),seen(7000,'paused'),seen(12000,'live')]},
        {source:'B',start:0,processLost:4000,samples:[seen(400,'live')]},
        {source:'B',start:8000,samples:[seen(8500,'join'),seen(11900,'live')]}]};
    const metric=label=>performanceRows({files,analysis:{order:[],rejected:[]}},data).find(m=>m.label.endsWith(label));
    assert.equal(metric('observed mic pause').a,'3010 ms');
    assert.equal(metric('relaunch to observed Join').b,'510 ms');
    assert.equal(metric('rejoin request to observed Live').a,'2970 ms');
    auth.slot=1;
    assert.equal(metric('rejoin request to observed Live'),undefined);
    // A relaunch after hangup still has a measurable pause, with no Join or rejoin.
    data.segments[2]={source:'B',start:13100,samples:[seen(13500,'ready')]};
    assert.equal(metric('observed mic pause').a,'3010 ms');
    assert.equal(metric('relaunch to observed Join'),undefined);
    assert.equal(metric('rejoin request to observed Live'),undefined);
});

test('Live windows account for observer cost and never cross a process exit',async()=>{
    const {observation}=await import('../scripts/performance.mjs');
    const item=(request,until,...states)=>({request,until,states});
    const active=item(1100,1450,'mic');
    const seen=item(1750,2360,'mic','live');
    assert.deepEqual(observation([{samples:[active,seen]}],1000,3000,'live'),
        {low:100,observed:1360,read:610});
    assert.deepEqual(observation([{samples:[active]},{samples:[seen]}],1000,3000,'live'),
        {low:0,observed:1360,read:610});
    assert.equal(observation([{samples:[active,seen]}],1000,2300,'live'),undefined);
    assert.equal(observation([{samples:[{...seen,unavailable:true}]}],1000,3000,'live'),undefined);
});

test('ready crossing revocation needs an enabled button on the ended call within its own interval',async()=>{
    const {observation}=await import('../scripts/performance.mjs');
    const sample=(request,until,...states)=>({request,until,states});
    const check=items=>observation([{samples:items}],1000,2000,'ready',200);
    const ended=sample(900,1167,'ended','ready');
    assert.deepEqual(check([ended]),{low:0,observed:167,read:267});
    assert.equal(check([sample(900,1100,'ready')]),undefined);
    assert.equal(check([sample(900,1100,'ended')]),undefined);
    assert.equal(check([sample(100,1100,'ended','ready')]),undefined);
    for (const state of ['away','mic','active']) {
        assert.equal(check([sample(900,1100,'ready','ended',state)]),undefined);
    }
    assert.equal(check([{...ended,unavailable:true}]),undefined);
    assert.equal(check([{...ended,until:2000}]),undefined);
    assert.equal(check([{...ended,until:990}]),undefined);
    assert.deepEqual(check([sample(1110,1210,'active'),sample(1300,1740,'ended','ready')]),
        {low:110,observed:740,read:440});
    assert.equal(observation([{samples:[sample(900,1100,'live')]}],1000,2000,'live',200),undefined);
});

test('observer shares only fresh matched controls and keeps actions exclusive',async()=>{
    const {Monitor,classify}=await import('./performance.mjs');
    const monitor=new Monitor({profile:{variant:'standard'}});
    const controls=new Set();
    const states=classify([{type:'Application',pid:3,children:[
        {AXLabel:'other sensitive text'}, {AXLabel:'Approve',enabled:false},
        {AXLabel:'Join Audio'}]}],3,controls);
    const hit={request:Date.now()-120,until:Date.now(),version:101,states,controls:[...controls]};
    assert.deepEqual(hit.controls,['join']);
    const slot={active:()=>true,latest:hit};
    monitor.channels.set('A',slot);
    const claim={source:'A',after:0,operation:'reserve',control:'join',version:101};
    for (const change of [{source:'B'},{version:100},{control:'approve'},{after:hit.until}]) {
        assert.deepEqual(monitor.observation({...claim,...change}),{});
    }
    slot.reading=true;
    assert.deepEqual(monitor.observation(claim),{});
    slot.reading=false;
    assert.equal(monitor.observation(claim),hit);
    assert.deepEqual(monitor.observation(claim),{});
    monitor.observation({...claim,operation:'release',version:100});
    assert.equal(slot.reserved,101);
    monitor.observation({...claim,operation:'release'});
    assert.equal(slot.latest,undefined);
    assert.deepEqual(monitor.observation({...claim,operation:'read'}),{});
    slot.latest={...hit,until:Date.now()-3000};
    assert.deepEqual(monitor.observation(claim),{});
    slot.latest=hit;
    slot.active=()=>false;
    assert.deepEqual(monitor.observation(claim),{});
});

test('screen quality distinguishes a delayed window from a slow final read and missing data',async()=>{
    const {screenQuality}=await import('../scripts/performance.mjs');
    assert.equal(screenQuality(undefined),'Unavailable');
    assert.equal(screenQuality({read:100,low:0,observed:8800}),'Delayed');
    assert.equal(screenQuality({read:1700,low:0,observed:500}),'Delayed');
    assert.equal(screenQuality({read:600,low:120,observed:1300}),'Bounded');
});

test('Live windows after Join use closer spaced independent reads only in expanded trials',async()=>{
    const {Monitor}=await import('./performance.mjs');
    const {observation,screenQuality}=await import('../scripts/performance.mjs');
    const monitor=new Monitor({profile:{variant:'standard'}});
    const channel={active:()=>true,reserved:101};
    monitor.channels.set('A',channel);
    const release={source:'A',operation:'release',version:101,transition:true};
    const pending={states:['active','mic']};
    // Measured reads from the prior visible recovery. The old 220 ms sleep
    // alone puts their combined observation interval over 1.5 seconds.
    const grade=()=>{
        const request=1096+monitor.readDelay(pending,0);
        return screenQuality(observation([{samples:[
            {...pending,request:429,until:1096,readMs:667},
            {states:['active','live'],request,until:request+641,readMs:641}
        ]}],0,4000,'live'));
    };
    assert.equal(grade(),'Delayed');
    monitor.observation({...release,version:100});
    assert.equal(grade(),'Delayed');
    monitor.observation(release);
    assert.equal(grade(),'Bounded');
    assert.equal(monitor.readDelay({states:['active','live','mic']},0),330);
    assert.equal(monitor.readDelay({states:['ready']},0),220);
    assert.equal(monitor.readDelay({unavailable:true},2),700);
    monitor.transitionUntil=performance.now()-1;
    assert.equal(grade(),'Delayed');
    channel.reserved=101;
    monitor.observation({...release,transition:false});
    assert.equal(grade(),'Delayed');
});

test('recovery order keeps every aligned Live update in the current launch regardless of raw wall time',async()=>{
    const {renewalOrder}=await import('../scripts/assertions-v3.mjs');
    const confirmed={source:'N',epoch:'server',seq:10,wall:11000,ms:1000,call:'call'};
    const screen={request:11001,until:11015,states:['live']};
    const data={variant:'instrumented',segments:[
        {source:'A',epoch:'a',samples:[{states:['live']},{states:['paused'],request:9000,until:9010},screen]},
        {source:'B',epoch:'b',processLost:8999,samples:[{states:['live']}]},
        {source:'B',epoch:'c',samples:[screen]}
    ]};
    const live=(source,epoch,seq)=>({source,epoch,seq,kind:'render',live:true,call:'call',wall:8000});
    const files=[[live('A','a',1),{source:'A',epoch:'a',kind:'peerPause',reason:'confirmed',seq:2,call:'call'},
        live('A','a',3),live('A','a',4)],[live('B','b',1)],[live('B','c',1)]];
    const aligned={server:'server',low:1010,high:1020};
    const order=['A/a/3','A/a/4','B/c/1'].map(ref=>({ref,aligned}));
    const check=()=>renewalOrder({confirmed,files,data,analysis:{order},returningSource:'B'});
    for (const [low,high,status] of [[1001,1002,'pass'],[1000,1010,'inconclusive'],[990,1000,'inconclusive'],
        [995,1005,'inconclusive'],[990,999,'fail']]) {
        order[0].aligned={...aligned,low,high};
        assert.equal(check(),status);
    }
    order[0].aligned={...aligned,server:'previous'};
    assert.equal(check(),'inconclusive');
    order[0].aligned=undefined;
    assert.equal(check(),'inconclusive');
    order[2].aligned={...aligned,low:800,high:900};
    assert.equal(check(),'fail');
});
