import { existsSync, lstatSync, unlinkSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { spawn, execFile } from 'node:child_process';
import { promisify } from 'node:util';
import { once } from 'node:events';
import { networkInterfaces, homedir, loadavg, freemem } from 'node:os';
import { setTimeout as delay } from 'node:timers/promises';
import { directory, regular, atomic, digest, requireOK, local, localServer, hex } from './private.mjs';
import { Library, name, collector, identity, bytesUsed, space } from './collector.mjs';
import { phoneAddresses, phoneDeployment, validOrigin } from '../Backend/phone-policy.mjs';
import { loadedBackendBuild } from '../Backend/diagnostics.mjs';
import { review } from './review.mjs';
import { Monitor, prepare, bundle, providerSnapshot, variants } from './performance.mjs';
import { Launcher, preflightBackend, startBackend, checkBackendBuild, helperBuild } from './launch.mjs';

const file=fileURLToPath(import.meta.url);
function currentBuild() {
    try { return helperBuild(); }
    catch { return undefined; } // Stop, status and recovery remain available.
}
const controllerBuild=currentBuild();
const starts=action=>['start','startBackend','assign','launch'].includes(action);
function requireCurrent(expected=controllerBuild) {
    requireOK(controllerBuild && expected===controllerBuild && currentBuild()===controllerBuild,'controller-build-mismatch');
}
const hostIPs=()=>Object.values(networkInterfaces()).flat().filter(x=>x.family==='IPv4').map(x=>x.address);
const phase=l=>l.external?'external':l.conflict?'conflict':l.error==='altered-or-missing'?'altered':l.receipt?'verified':
    l.withheld&&!l.recovery?'withheld':l.sealed?'transferring':l.error?'recovery pending':'waiting';
// Keep historical runs readable and stoppable, even when their build has been retired.
const canLaunch=p=>p.variant==null || (p.mode==='simulator' && p.deviceHub===true && variants.includes(p.variant));
const socketName='controller.sock';
function validateBackend({mode,ports,approval,port,host}) {
    if (mode==='phone') requireOK(phoneAddresses().includes(host),'private-phone-address');
    requireOK(['simulator','phone'].includes(mode) && Array.isArray(ports) && ports.length===3 &&
        new Set([...ports,port]).size===4 && [...ports,port].every(x=>Number.isInteger(x) && x>1023 && x<=65535),'invalid-ports');
    const url=URL.canParse(approval) && new URL(approval);
    requireOK(url && url.origin===approval && (mode==='phone'
        ? validOrigin(approval,'https') && Number(url.port)===ports[0]
        : approval==='http://127.0.0.1:'+ports[0]),'approval-origin');
}

// Mapping lives in the private Mac library, separate from both credentials and reports.
function simulatorPairs(root) {
    const file=join(root,'simulator-pairs.json');
    if (!existsSync(file)) return [];
    const pairs=JSON.parse(regular(file,16384));
    const ids=new Set(), devices=new Set();
    requireOK(Array.isArray(pairs),'invalid-pairs');
    for (const pair of pairs) {
        requireOK(typeof pair.id==='string' && /^[a-z][a-z0-9-]{0,31}$/.test(pair.id) && !ids.has(pair.id)
            && typeof pair.name==='string' && pair.name.length>0 && pair.name.length<=64,'invalid-pairs');
        ids.add(pair.id);
        for (const key of [pair.john,pair.mark]) {
            requireOK(typeof key==='string' && /^[A-F0-9]{8}-(?:[A-F0-9]{4}-){3}[A-F0-9]{12}$/.test(key)
                && !devices.has(key),'invalid-pairs');
            devices.add(key);
        }
    }
    return pairs.map(({id,name,john,mark})=>({id,name,john,mark}));
}

function compatible(status,profile,root) {
    if (status?.protocol!==1 || !status.ready || status.phones!==(profile.mode==='phone')
        || status.port!==profile.ports[0] || status.approval!==profile.approval) return false;
    if (profile.mode==='simulator') {
        return (status.enrollment??'default')===(profile.enrollment??'default')
            && status.media==='ws://127.0.0.1:'+profile.ports[1];
    }
    try {
        const selected=phoneDeployment(join(root,'phones'),profile.ports[0],profile);
        return status.host===selected.bind && status.media===selected.media;
    } catch { return false; }
}

export class Controller {
    constructor(root) {
        this.lib=new Library(root);
        this.root=this.lib.root;
        this.pairs=simulatorPairs(this.root);
        this.adapter=new Launcher(this.root);
        this.listeners=new Map();
        this.pending=new Set();
        this.monitors=new Map();
        this.build=loadedBackendBuild;
        this.nodeSocket=join(this.root,'approval.sock');
    }
    enrollment(p) {
        const selected=p.enrollment??'default';
        if (p.mode!=='simulator' || p.ports[0]!==8787) {
            requireOK(selected==='default','invalid-enrollment');
            return 'default';
        }
        requireOK(selected==='default' || this.pairs.some(x=>x.id===selected),'invalid-enrollment');
        for (const key of [p.A,p.B].filter(Boolean)) {
            const pair=this.pairs.find(x=>[x.john,x.mark].includes(key.toUpperCase()));
            requireOK((pair?.id??'default')===selected,'wrong-enrollment');
        }
        return selected;
    }
    async listen(r) {
        const {host,port,destination}=r.profile;
        if (this.listeners.has(destination)) {
            const entry=this.listeners.get(destination);
            await entry.ready;
            return entry;
        }
        const tls=identity(this.root,host);
        const wire=collector(this.lib,tls,destination);
        const entry={...wire,pin:tls.pin};
        this.listeners.set(destination,entry);
        try {
            wire.server.listen(port,host);
            entry.ready=once(wire.server,'listening');
            await entry.ready;
            return entry;
        } catch {
            this.listeners.delete(destination);
            requireOK(false,'collector-port-unavailable');
        }
    }
    async serviceStatus() {
        try { return await local(this.nodeSocket,{action:'status'},1200); }
        catch (e) {
            if (['ENOENT','ECONNREFUSED'].includes(e.code)) return null;
            requireOK(false,'backend-status-unavailable');
        }
    }
    async backendOperation(operation) {
        requireOK(!this.changingBackend,'backend-busy');
        this.changingBackend=true;
        try { return await operation(); }
        finally { this.changingBackend=false; }
    }
    async startService(profile,run,visit) {
        requireCurrent();
        return this.backendOperation(async()=>{
            validateBackend(profile);
            this.enrollment(profile);
            checkBackendBuild(this.build);
            // Retain the boot identity even if this process is first recorded in a later test.
            const owner=visit??{};
            const arm=run && {action:'start',run:run.run,launch:visit.launch,until:run.until};
            const status=await startBackend(this.root,profile,()=>this.serviceExit(run,owner),arm);
            requireOK(compatible(status,profile,this.root),'incompatible');
            checkBackendBuild(this.build,status);
            owner.boot=status.boot;
            return status;
        });
    }
    async stopService(boot) {
        return this.backendOperation(async()=>{
            const status=await this.serviceStatus();
            requireOK(status?.canStop && status.ready && hex(boot) && boot===status.boot,'backend-changed');
            const result=await local(this.nodeSocket,{action:'shutdown',boot},18000)
                .catch(()=>requireOK(false,'shutdown-unconfirmed'));
            requireOK(result.boot===boot && result.drained===true,'shutdown-unconfirmed');
            if (status.active) {
                const r=this.lib.runs.get(status.active.run);
                const l=r?.launches.find(x=>x.launch===status.active.launch);
                if (l && !l.receipt && !r.retired) {
                    requireOK(result.last?.closed && result.last.epoch===l.epoch,'backend-recovery-pending');
                    l.earlyStop=true;
                    l.failed=result.last.failed;
                    l.exit=Date.now();
                    this.lib.save(r,l,'backend-stopped');
                    this.nodeFile(r,l);
                }
            }
            return {};
        });
    }
    checkAttachment(profile,live) {
        // The blind lab deliberately changes server.mjs. Only its isolated,
        // custom-port simulator may attach to that exact fixture build.
        const record=join(this.root,'fixture-build.json');
        if (live?.port===18787 && live.phones===false && profile.mode==='simulator' && profile.variant==null
            && profile.ports.join(',')==='18787,17880,17882' && this.root.startsWith('/private/tmp/')
            && existsSync(record) && live.build!==this.build) {
            checkBackendBuild(this.build);
            const fixture=JSON.parse(regular(record,512));
            requireOK(fixture.baseline===this.build && /^[a-f0-9]{64}$/.test(fixture.build)
                && live.build===fixture.build,'backend-build-mismatch');
            return;
        }
        checkBackendBuild(this.build,live);
    }
    async start(p) {
        requireCurrent();
        requireOK(canLaunch(p),'invalid-variant');
        requireOK(p.mode!=='phone' || p.phoneConsent===true,'confirm-phone-consent');
        const {mode,host,port,ports,approval}=p;
        requireOK(['simulator','phone'].includes(mode) && hostIPs().includes(host) && (mode==='simulator')===(host==='127.0.0.1'));
        validateBackend(p);
        const enrollment=this.enrollment(p);
        const existing=await this.serviceStatus();
        if (existing && (p.together || existing.phones===(mode==='phone'))) {
            requireOK(compatible(existing,{...p,enrollment},this.root),'different-backend-running');
            if (p.together) requireOK(!existing.active,'backend-already-recording');
        }
        this.checkAttachment(p,existing);
        // Fail before launching phones if Terminal already owns the simulator ports.
        if (p.together && !existing && mode==='simulator' && ports[0]===8787) await preflightBackend(p);
        requireOK(!p.A || !p.B || p.A!==p.B,'choose-distinct-participants');
        const deviceHub=mode==='simulator' && p.deviceHub===true;
        const profile={mode,host,port,ports,approval,deviceHub,enrollment,destination:'https://'+host+':'+port,A:p.A,B:p.B,executable:p.executable,
            probes:p.probes===true && p.variant!=='standard'};
        if (p.variant!=null) {
            profile.variant=p.variant;
            const checkIdle=async()=>{
                const live=await this.serviceStatus();
                checkBackendBuild(this.build,live);
                requireOK(!live || (compatible(live,profile,this.root) && !live.active && live.callRunning===false),'finish-call');
                requireOK(![...this.lib.runs.values()].some(r=>!r.stop && !r.retired),'finish-call');
            };
            await checkIdle();
            profile.image=await prepare(this.adapter,profile,checkIdle);
        }
        const r=this.lib.create(profile,p.minutes,p.description);
        if (profile.variant) this.monitors.set(r.run,new Monitor(r));
        try { await this.listen(r); }
        catch (e) { r.collectorError=e.safe??'offline'; this.lib.save(r,null,'collector-failed'); }
        if (p.together && !r.collectorError) {
            if (deviceHub) {
                await this.launch(r,'N',!!existing);
                if (r.launches[0].build && !r.launches[0].error) {
                    await Promise.all(['A','B'].filter(s=>profile[s]).map(s=>this.launch(r,s,false)));
                }
            } else {
                await Promise.all(r.expected.filter(s=>s==='N' || profile[s])
                    .map(s=>this.launch(r,s,s==='N' && !!existing)));
            }
        }
        return r;
    }
    async launch(r,source,attach,previous,recoverInterrupted=false) {
        requireCurrent();
        requireOK(canLaunch(r.profile),'invalid-variant');
        const l=previous??this.lib.reserve(r,source,attach);
        if (this.pending.has(l.launch) || r.stop || r.retired) return;
        this.pending.add(l.launch);
        const started=performance.now();
        const timing={load1:loadavg()[0],freeMiB:Math.round(freemem()/1048576)};
        const elapsed=()=>Math.round(performance.now()-started);
        (l.timings??=[]).push(timing);
        try {
            if (source==='N') {
                const status=attach ? await this.serviceStatus() : await this.startService(r.profile,r,l);
                requireOK(compatible(status,r.profile,this.root),'incompatible');
                this.checkAttachment(r.profile,status);
                l.expectedBuild=status.build;
                const info=await local(this.nodeSocket,{action:'start',run:r.run,launch:l.launch,until:r.until,attach});
                requireOK(info.run===r.run && info.launch===l.launch && hex(info.epoch),info.error??'incompatible');
                Object.assign(l,{epoch:info.epoch,boot:info.boot,build:info.build,contact:Date.now()});
            } else {
                if (r.profile.mode==='simulator' && r.profile.ports?.[0]===8787) {
                    this.enrollment(r.profile);
                    const live=await this.serviceStatus();
                    requireOK(!live || live.phones || (live.enrollment??'default')===r.profile.enrollment,'different-backend-running');
                }
                let checked;
                if (r.profile.deviceHub && r.profile.mode==='simulator') {
                    const key=r.profile[source];
                    const booted=await this.adapter.boot(key);
                    timing.bootReadyMs=elapsed();
                    checked={key,info:await this.adapter.check('simulator',key,booted)};
                    timing.checkedMs=elapsed();
                    if (r.profile.variant) {
                        requireOK(checked.info.build===r.profile.image,'install-mismatch');
                        requireOK(!checked.info.running && !attach,'already-running');
                        const prior=r.launches.findLast(x=>x!==l && x.source===source && x.build);
                        if (prior && !prior.receipt && !prior.withheld) {
                            prior.exit=Date.now();
                            if (recoverInterrupted && !prior.external) await this.interrupted(r,prior);
                        }
                    } else requireOK(checked.info.debug===true,'install-debug');
                    if (!attach && checked.info.running) {
                        attach=true;
                        l.attach=true;
                    }
                }
                requireOK(!r.stop && Date.now()<r.until,'authorization-ended');
                const key=r.profile[source];
                const start=Date.now();
                let info;
                if (r.profile.variant==='standard') {
                    const result=await this.adapter.run('simctl','launch',key,bundle);
                    requireOK(/^com\.ymangt\.SecureCom: \d+$/.test(result),'launch-unconfirmed');
                    info={...checked.info,pid:Number(result.split(': ')[1])};
                    Object.assign(l,{external:true,build:info.build});
                } else {
                    const {pin}=await this.listen(r);
                    const ticket={...this.lib.issue(r,l),pin};
                    info=await this.adapter.provision(r.profile.mode,key,ticket,attach?(r.profile.deviceHub?'foreground':'attach'):'launch',
                        ()=>!r.stop && !r.retired && Date.now()<r.until,checked);
                }
                l.expectedBuild=info.build;
                l.os=info.os;
                const monitor=this.monitors.get(r.run);
                if (monitor && info.pid) void monitor.watch(l,key,info.pid,start).catch(()=>{monitor.data.incomplete=true;});
            }
            timing.launchMs=elapsed();
            l.error=undefined;
            this.lib.save(r,l,attach?'attach-offered':'launched');
        } catch(e) {
            timing.failedMs=elapsed();
            l.error=e.safe??'launch-unconfirmed';
            this.lib.save(r,l,'launch-unconfirmed');
        } finally { this.pending.delete(l.launch); }
        if (r.stop && source==='N') await this.closeNode(r,l);
    }
    serviceExit(r,l) {
        // A service can outlive its first test. Attribute its exit to each open epoch on that boot.
        for (const run of this.lib.runs.values()) {
            if (run.retired) continue;
            for (const visit of run.launches) {
                if (visit.source!=='N' || visit.receipt || (visit!==l && (!l.boot || visit.boot!==l.boot))) continue;
                visit.exit=Date.now();
                visit.error='service-exit';
                this.lib.save(run,visit,'service-exit');
            }
        }
    }
    async closeNode(r,l) {
        if (!l.epoch || l.receipt) return;
        try {
            const info=await local(this.nodeSocket,{action:'stop',run:r.run,launch:l.launch},2000);
            requireOK(info.closed && info.epoch===l.epoch);
            l.ack=Date.now();
            l.failed=info.failed;
            this.nodeFile(r,l);
        } catch { l.error='backend-recovery-pending'; this.lib.save(r,l,'stop-pending'); }
    }
    nodeFile(r,l) {
        const data=regular(join(this.lib.dir(r),'node',name(l)));
        l.sealed={at:Date.now(),bytes:data.length,sha256:digest(data)};
        this.lib.admit(r,l,data,l.sealed);
    }
    // Explicit simulator-only recovery after the operator confirms a force quit.
    // An interrupted log has no footer. Never turn a privacy stop into consent.
    async interrupted(r,l) {
        try {
            const dir=await this.adapter.run('simctl','get_app_container',r.profile[l.source],bundle,'data');
            const data=regular(join(dir,'Library/Application Support/Diagnostics',r.run,name(l)));
            requireOK(!r.stop && !l.withheld && !l.receipt && !l.sealed && !data.includes('"kind":"end"'));
            l.interrupted=true;
            this.lib.admit(r,l,data,{bytes:data.length,sha256:digest(data)});
        } catch { l.interrupted=undefined; l.error='interrupted-log-unavailable'; }
    }
    async recover(r,l) {
        requireOK(!l?.external,'external-only');
        requireOK(!r.retired && r.stop && l && !l.receipt);
        if (l.source==='N') {
            await this.closeNode(r,l);
            if (!l.receipt) {
                const status=await local(this.nodeSocket,{action:'status'},2000).catch(()=>null);
                requireOK(l.epoch && (l.exit || (status?.boot && status.boot!==l.boot)),'confirm-service-exit');
                this.nodeFile(r,l);
            }
            return;
        }
        const {pin}=await this.listen(r);
        const ticket={...this.lib.issue(r,l,true),pin};
        await this.adapter.provision(r.profile.mode,r.profile[l.source],ticket,'recover');
    }
    async stop(r) {
        this.lib.stop(r);
        const monitor=this.monitors.get(r.run);
        if (monitor) {
            const bytes=JSON.stringify({...monitor.data,stop:r.stop.at});
            atomic(join(this.lib.dir(r),'performance.json'),bytes);
            r.performance=digest(bytes);
            this.monitors.delete(r.run);
            this.lib.save(r,null,'observations-saved');
        }
        this.listeners.get(r.profile.destination)?.wake(r);
        await Promise.all(r.launches.filter(l=>l.source==='N').map(l=>this.closeNode(r,l)));
    }
    async publish(r) {
        if (this.pending.has(r.run)) return;
        this.pending.add(r.run);
        try {
            const dir=this.lib.dir(r);
            const inventory=r.launches.map(l=>({source:l.source,epoch:l.epoch,attach:l.attach,earlyStop:l.earlyStop,failed:!!l.failed,
                interrupted:l.interrupted,external:l.external,os:r.profile.variant?l.os:undefined,received:l.receipt?.sha256,manual:!!l.manual,loss:!!l.receipt?.loss,overlap:!!l.overlap,conflict:!!l.conflict,
                mismatch:!!(l.expectedBuild && l.build && l.expectedBuild!==l.build),status:l.withheld && !l.receipt ? "withheld" : phase(l),seq:l.receipt?.seq??l.seq,
                requested:r.stop.at,ack:l.ack,sealed:l.sealed?.at,verified:l.receipt?.at,exit:l.exit,
                launchAt:l.at,controlBytes:l.controlBytes,reportedDrops:l.drops,reason:l.error}));
            const context={inventory,interruptionReview:inventory.some(x=>x.interrupted)?1:undefined,variant:r.profile.variant,image:r.profile.image,performance:r.performance,number:r.number,expected:r.expected,mode:r.profile.mode,probes:r.profile.probes,
                duration:r.until-r.start,annotations:r.annotations??{},osReports:r.osReports??[]};
            const key=digest(JSON.stringify(context));
            if (r.revisions.at(-1)?.key===key) return;
            // A crash between rename and index update must not overwrite an existing revision.
            let revision=(r.revisions.at(-1)?.revision??0)+1;
            while (existsSync(join(dir,'review-'+String(revision).padStart(3,'0')))) revision++;
            const out='review-'+String(revision).padStart(3,'0');
            const spec={...context,run:r.run,revision,parent:r.revisions.at(-1)?.digest};
            const request=join(dir,'publication.json');
            atomic(request,JSON.stringify(spec));
            await promisify(execFile)(process.execPath,[fileURLToPath(new URL('./publish.mjs',import.meta.url)),dir,out],
                {timeout:60000,env:{}});
            const manifest=regular(join(dir,out,'manifest.json'),24_000_000);
            const {coverage,calls,live}=JSON.parse(manifest);
            r.revisions.push({key,revision,out,coverage,calls,live,digest:digest(manifest),at:Date.now()});
            r.publishError=false;
            this.lib.save(r,null,'published');
        } catch { r.publishError=true; this.lib.save(r,null,'publication-failed'); }
        finally { this.pending.delete(r.run); }
    }
    async tick() {
        if (this.ticking) return;
        this.ticking=true;
        try {
            const status=await local(this.nodeSocket,{action:'status'},1200).catch(()=>null);
            for (const [destination,wire] of this.listeners) {
                if (![...this.lib.runs.values()].some(r=>!r.retired && r.profile.destination===destination &&
                    (!r.stop || r.launches.some(l=>l.expires>Date.now())))) {
                    this.listeners.delete(destination);
                    wire.server.close();
                }
            }
            for (const r of this.lib.runs.values()) {
                if (r.deleted || r.retired) continue;
                if (!r.stop && r.until<=Date.now()) await this.stop(r);
                for (const l of r.launches) {
                    if (l.source==='N' && status?.active?.launch===l.launch) {
                        l.contact=Date.now();
                        Object.assign(l,status.active);
                        if (r.stop) await this.closeNode(r,l);
                    }
                    if (!r.stop && canLaunch(r.profile) && !l.build && l.error==='waiting-for-device' && Date.now()-(l.retry??l.at)>10000) {
                        l.retry=Date.now();
                        void this.launch(r,l.source,l.attach,l);
                    }
                }
                if (r.stop && (Date.now()-r.stop.at>=5000 || r.expected.every(s=>r.launches.some(l=>l.source===s && (l.receipt || l.external))))) {
                    await this.publish(r);
                }
            }

        } finally { this.ticking=false; }
    }
    snapshot(status) {
        const runs=[...this.lib.runs.values()].filter(r=>!r.deleted).sort((a,b)=>b.number-a.number).map(r=>({
            run:r.run,number:r.number,description:r.description,expected:r.expected,mode:r.profile.mode,unassigned:['A','B'].filter(s=>!r.profile[s]),
            variant:r.profile.variant,enrollment:r.profile.enrollment,simulators:r.profile.deviceHub && !r.retired ? [r.profile.A,r.profile.B].filter(Boolean):undefined,
            destination:r.profile.destination,start:r.start,until:r.until,stop:r.stop?.at,bytes:bytesUsed(r),
            collectorError:r.collectorError,publishError:r.publishError,revisions:r.revisions,
            launches:r.launches.map(({tokenHash,...l})=>({...l,collection:phase(l)})),
            clips:r.clips??[],retired:r.retired,deletionPending:r.deletionPending,history:r.history.slice(-60),path:this.lib.dir(r)
        }));
        return {runs,controllerBuild,variants:true,pairs:this.pairs,serviceEnrollment:status && !status.phones ? status.enrollment??'default':undefined,
            backendControls:true,terminalBackend:true,deviceHub:true,ready:!!status?.ready,serviceBuild:status?.build??this.build,
            serviceMode:status?(status.phones?'phone':'simulator'):undefined,
            serviceHost:status?.host,serviceApproval:status?.approval,serviceMedia:status?.media,
            serviceBoot:status?.canStop?status.boot:undefined,servicePort:status?.port,
            serviceRecording:!!status?.active,available:space(this.root),damaged:this.lib.broken.length,root:this.root};
    }
    async act(p) {
        if (starts(p.action)) requireCurrent(p.expectedControllerBuild);
        if (p.action==='status') return this.snapshot(await this.serviceStatus());
        if (p.action==='startBackend') { await this.startService(p); return {}; }
        if (p.action==='stopBackend') return this.stopService(p.boot);
        if (p.action==='devices') return {devices:await this.adapter.devices(p.mode),addresses:p.mode==='phone'?phoneAddresses():hostIPs()};
        if (p.action==='check') return this.adapter.check(p.mode,p.key);
        if (p.action==='start') {
            requireOK(!this.preparing,'backend-busy');
            this.preparing=true;
            try { return {run:(await this.start(p)).run}; }
            finally { this.preparing=false; }
        }
        const r=this.lib.runs.get(p.run);
        requireOK(r && !r.deleted,'unknown-run');
        if (p.action==='assign' || p.action==='launch') requireOK(canLaunch(r.profile),'invalid-variant');
        const l=r.launches.find(l=>l.launch===p.launch);
        if (p.action==='delete') requireOK(!this.pending.has(r.run) &&
            !r.launches.some(x=>this.pending.has(x.launch)),'wait-for-publication');
        if (r.retired) requireOK(['metrics','reviewed','handoff','ai','delete'].includes(p.action),'staging-deleted');
        switch (p.action) {
        case 'releaseCheck': {
            const monitor=this.monitors.get(r.run);
            requireOK(monitor && !monitor.data.measurementEnd && !r.stop && r.profile.mode==='simulator'
                && r.profile.ports.join(',')==='8787,7880,7882' && r.profile.enrollment==='iphone17'
                && ['standard','instrumented'].includes(r.profile.variant)
                && ['pass','fail','inconclusive'].includes(p.enrollment),'invalid-release-check');
            monitor.data.measurementEnd=Date.now();
            const provider=await providerSnapshot(r,()=>this.serviceStatus()).catch(()=>undefined);
            requireOK(!r.stop && !r.retired,'recording-ended');
            monitor.data.release={enrollment:p.enrollment,provider};
            return {recorded:true};
        }
        case 'observation': {
            const monitor=this.monitors.get(r.run);
            requireOK(monitor && !r.stop && r.profile.mode==='simulator' && ['A','B'].includes(p.source)
                && ['read','reserve','release'].includes(p.operation) && Number.isSafeInteger(p.after),'observer-unavailable');
            return monitor.observation(p);
        }
        case 'assign':
            requireOK(!r.stop && ['A','B'].includes(p.source) && !r.profile[p.source] &&
                (await this.adapter.devices(r.profile.mode)).some(d=>d.id===p.key) && ![r.profile.A,r.profile.B].includes(p.key));
            this.enrollment({...r.profile,[p.source]:p.key});
            r.profile[p.source]=p.key;
            this.lib.save(r,null,'assigned');
            break;
        case 'launch': {
            // Manual launches can follow preparation by minutes. Recheck the
            // actual service and the packaged inputs before touching a device.
            const live=await this.serviceStatus();
            if (live && live.phones===(r.profile.mode==='phone'))
                requireOK(compatible(live,r.profile,this.root),'different-backend-running');
            this.checkAttachment(r.profile,live);
            await this.launch(r,p.source,!!p.attach,undefined,p.recoverInterrupted===true);
            break;
        }
        case 'stop': await this.stop(r); break;
        case 'recover': await this.recover(r,l); break;
        case 'retry': await this.listen(r); r.collectorError=undefined; this.lib.save(r,null,'retry'); break;
        case 'mark':
            requireOK(!r.stop);
            r.mark=(r.mark??0)+1;
            const node=r.launches.findLast(l=>l.source==='N' && !l.receipt);
            if (node) void local(this.nodeSocket,{action:'mark',run:r.run,launch:node.launch,mark:r.mark},1500).catch(()=>{});
            this.lib.save(r,null,'mark');
            this.listeners.get(r.profile.destination)?.wake(r);
            break;
        default: return review(this.lib,r,l,p);
        }
        return {};
    }
}

async function daemon(root) {
    const c=new Controller(root);
    const path=join(root,socketName);
    if (existsSync(path)) {
        requireOK(lstatSync(path).isSocket());
        const status=await local(path,{action:'status'}).catch(()=>null);
        if (status) return;
        unlinkSync(path);
    }
    const control=localServer(path,p=>c.act(p));
    await once(control,'listening');
    for (const r of c.lib.runs.values()) if (!r.deleted && !r.retired && (!r.stop || r.launches.some(l=>l.expires>Date.now()))) {
        await c.listen(r).then(()=>{r.collectorError=undefined;}).catch(()=>{r.collectorError='offline';});
    }
    setInterval(()=>c.tick().catch(()=>{}),1500);
}

if (process.argv[1] && pathToFileURL(process.argv[1]).href===import.meta.url) {
    process.umask(0o077);
    try {
        const root=directory(process.env.SC_LIBRARY ?? join(homedir(),'Library/Application Support/SecureCom Diagnostics'));
        const path=join(root,socketName);
        if (process.argv[2]==='serve') await daemon(root);
        else {
            const input=JSON.parse(readFileSync(0,'utf8'));
            let running=await local(path,{action:'status'},3000).catch(()=>null);
            if (!running) {
                const child=spawn(process.execPath,[file,'serve'],{stdio:'ignore',detached:true});
                child.unref();
                for (let i=0;i<50;i++) {
                    await delay(100);
                    running=await local(path,{action:'status'}).catch(()=>null);
                    if (running) break;
                }
            }
            const mismatch=starts(input.action) && (!controllerBuild || !running || running.controllerBuild!==controllerBuild);
            if (starts(input.action)) input.expectedControllerBuild=controllerBuild;
            console.log(JSON.stringify(mismatch ? {error:'controller-build-mismatch'} : await local(path,input,710000)));
        }
    } catch { console.log('{"error":"helper-unavailable"}'); process.exitCode=1; }
}
