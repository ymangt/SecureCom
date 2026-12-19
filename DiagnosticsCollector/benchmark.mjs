import { createService } from '../Backend/server.mjs';
import { capture } from '../Backend/diagnostics.mjs';
import { once } from 'node:events';
import { join } from 'node:path';
import { Library, identity, collector } from './collector.mjs';
import { atomic, directory, requireOK } from './private.mjs';
const root=directory(process.argv[2]);
const lib=new Library(root);
requireOK(!lib.runs.size);
const host='127.0.0.1', port=18445, destination='https://'+host+':'+port;
const tls=identity(root,host);
const {server,wake}=collector(lib,tls,destination);
server.listen(port,host);
await once(server,'listening');
const tickets=[];
const probes=new Map();
// Use the actual unauthenticated route. Select only one of this fixture's own recorders.
const {server:clock}=createService({directory:join(root,'fixture'),diagnostics:{
    calibrating:true,
    request:(req,res)=>probes.get(req.headers['x-sc-observation']?.split('.')[0])?.request(req,res)
}});
clock.listen(0,host);
await once(clock,'listening');
for(let i=0;i<44;i++) {
    const r=lib.create({mode:'simulator',destination,approval:'http://127.0.0.1:'+clock.address().port,probes:true},15);
    probes.set(r.run,capture(lib.dir(r),r.run));
    const l=lib.reserve(r,'A');
    tickets.push({...lib.issue(r,l),pin:tls.pin});
}
atomic(join(root,'tickets.json'),JSON.stringify(tickets));
// Hold the command until the second request, after input shutdown. The optional stress
// variant deliberately overlaps a Mac journal sync with the foreground fixture.
const stress=process.env.SC_OVERLAP==='1';
const counts=new Map();
server.on('request',req=>{
    const run=req.headers['x-run'];
    counts.set(run,(counts.get(run)??0)+1);
});
const timer=setInterval(()=>{
    for (const r of lib.runs.values()) if (!r.stop && r.launches[0].contact && (stress || counts.get(r.run)>1)) {
        lib.stop(r); wake(r);
    }
    if ([...lib.runs.values()].filter(r=>r.launches[0].receipt).length===22) {
        clearInterval(timer);
        server.close();
        clock.close();
        for (const log of probes.values()) void log.close('remote');
    }
},5);
setTimeout(()=>process.exit(1),900000).unref();
