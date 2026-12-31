import { execFile, spawn } from 'node:child_process';
import { promisify } from 'node:util';
import { join } from 'node:path';
import { existsSync, lstatSync, readFileSync, unlinkSync, writeFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import net from 'node:net';
import dgram from 'node:dgram';
import { setTimeout as delay } from 'node:timers/promises';
import { atomic, directory, digest, requireOK, id, local } from './private.mjs';
import { phoneAddresses, phoneDeployment } from '../Backend/phone-policy.mjs';
import { backendBuild, moduleDigest } from '../Backend/diagnostics.mjs';

const bundle='com.ymangt.SecureCom';
const uuid=/^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i;
async function xcrun(tool,...args) {
    const { stdout } = await promisify(execFile)('/usr/bin/xcrun',[tool,...args],{timeout:args[0]==='bootstatus'?100000:20000,maxBuffer:4194304});
    return stdout.trim();
}

export class Launcher {
    constructor(root,run=xcrun) { this.root=root; this.run=run; }
    async device(...args) {
        // Everything after -- is the launch target and its arguments.
        const boundary=args.indexOf('--');
        args.splice(boundary<0?args.length:boundary,0,'--timeout','15','--json-output','-');
        const json=JSON.parse(await this.run('devicectl',...args));
        requireOK(json.info?.outcome==='success' && json.result,'device-operation-failed');
        return json.result;
    }
    async devices(mode) {
        if (mode==='simulator') {
            // Share only an in-flight inventory. Never cache a pre-boot result.
            this.inventory ??= this.run('simctl','list','devices','available','--json')
                .finally(()=>{ this.inventory=undefined; });
            const {devices}=JSON.parse(await this.inventory);
            return Object.entries(devices).filter(([runtime])=>runtime.includes('iOS-')).flatMap(([runtime,values])=>
                values.filter(d=>uuid.test(d.udid) && d.deviceTypeIdentifier?.includes('.iPhone-')).map(d=>({
                    id:d.udid,name:d.name,status:d.state,os:runtime.split('iOS-').at(-1).replaceAll('-','.')
                })));
        }
        requireOK(mode==='phone');
        const {devices}=await this.device('list','devices');
        return devices.filter(d=>uuid.test(d.identifier) && d.hardwareProperties?.deviceType==='iPhone').map(d=>({
            id:d.identifier, name:d.deviceProperties?.name ?? 'iPhone',
            status:d.connectionProperties?.pairingState==='paired' && d.deviceProperties?.developerModeStatus==='enabled'
                ? 'Paired' : 'Check pairing and Developer Mode',
        }));
    }
    async boot(key) {
        requireOK(uuid.test(key),'select-device');
        const device=(await this.devices('simulator')).find(d=>d.id===key);
        requireOK(device,'waiting-for-device');
        if (device.status!=='Booted') {
            await this.run('simctl','bootstatus',key,'-b').catch(()=>requireOK(false,'simulator-boot-failed'));
            return;
        }
        return device;
    }
    async check(mode,key,booted) {
        requireOK(uuid.test(key),'select-device');
        const d=mode==='simulator' && booted?.id===key ? booted :
            (await this.devices(mode)).find(d=>d.id===key);
        requireOK(d && ['Booted','Paired'].includes(d.status),'waiting-for-device');
        if (mode==='simulator') {
            const [app,tasks]=await Promise.all([
                this.run('simctl','get_app_container',key,bundle,'app'),
                this.run('simctl','spawn',key,'launchctl','list')
            ]);
            const debug=join(app,'SecureCom.debug.dylib');
            const bin=existsSync(debug)?debug:join(app,'SecureCom');
            requireOK(existsSync(bin),'install-debug');
            return {build:digest(readFileSync(bin)),debug:existsSync(debug),os:d.os,running:tasks.split('\n').some(line=>/^\d+\s/.test(line) && line.includes(bundle+'['))};
        }
        const apps=await this.device('device','info','apps','--device',key)
            .catch(error=>{
                // A paired phone can still be locked or unreachable. No launch has been attempted.
                if (!error.safe || error.safe==='device-operation-failed') requireOK(false,'waiting-for-device');
                throw error;
            });
        const app=apps.apps?.find(a=>a.bundleIdentifier===bundle);
        requireOK(app,'install-debug');
        const {runningProcesses}=await this.device('device','info','processes','--device',key)
            .catch(()=>requireOK(false,'waiting-for-device'));
        requireOK(Array.isArray(runningProcesses),'unknown-process-state');
        const paths=runningProcesses.map(p=>p.executable ?? p.executableURL);
        requireOK(!paths.length || paths.some(p=>typeof p==='string'),'unknown-process-state');
        return {version:String(app.bundleVersion??'unknown'),running:paths.some(path=>typeof path==='string' &&
            path.endsWith('/SecureCom.app/SecureCom'))};
    }
    async provision(mode,key,ticket,action,authorized=()=>true,checked) {
        const prechecked=mode==='simulator' && checked?.key===key;
        const info=prechecked ? checked.info : await this.check(mode,key);
        requireOK(authorized(),'authorization-ended');
        // Only Device Hub can verify a managed Release image. Legacy launches use installed Debug.
        if (mode==='simulator' && !prechecked && action!=='recover') requireOK(info.debug===true,'install-debug');
        const file='sc-'+ticket.launch+'.json';
        requireOK(action!=='launch' || !info.running,'already-running-use-attach');
        if (mode==='simulator') {
            const data=await this.run('simctl','get_app_container',key,bundle,'data');
            requireOK(authorized(),'authorization-ended');
            const tmp=join(data,'tmp');
            requireOK(lstatSync(tmp).isDirectory());
            atomic(join(tmp,file),JSON.stringify(ticket));
            if (action==='launch' || action==='foreground') {
                requireOK(authorized(),'authorization-ended');
                // Bringing an open app forward must not restart it or bypass the Join button.
                const result=await this.run('simctl','launch',key,bundle,
                    ...(action==='launch'?['--sc-managed',ticket.launch]:[]));
                requireOK(/^com\.ymangt\.SecureCom: \d+$/.test(result),'launch-unconfirmed');
                info.pid=Number(result.split(': ')[1]);
            }
        } else {
            const path=join(this.root,'invitation-'+id());
            writeFileSync(path,JSON.stringify(ticket),{flag:'wx',mode:0o600});
            try {
                await this.device('device','copy','to','--device',key,'--domain-type','appDataContainer',
                    '--domain-identifier',bundle,'--source',path,'--destination','tmp/'+file);
            } finally { unlinkSync(path); }
            if (action==='launch') {
                requireOK(authorized(),'authorization-ended');
                const result=await this.device('device','process','launch','--device',key,'--',bundle,'--sc-managed',ticket.launch);
                requireOK(Number.isInteger(result.process?.processIdentifier),'launch-unconfirmed');
            }
        }
        return info;
    }
}

function available(port,udp=false,host='127.0.0.1') {
    return new Promise((resolve,reject)=>{
        const s=udp?dgram.createSocket('udp4'):net.createServer();
        s.once('error',()=>reject(Object.assign(Error(),{safe:'port-busy'})));
        const ready=()=>s.close(resolve);
        if (udp) s.bind(port,'127.0.0.1',ready);
        else s.listen(port,host,ready);
    });
}
const packagedBackend=fileURLToPath(new URL('../Backend/',import.meta.url));
const location=fileURLToPath(new URL('../project-backend.txt',import.meta.url));

// These are the runtime imports of controller.mjs, including the separate
// publication worker and the reader it launches. Verify backend-only files
// independently so a stale provider cannot impersonate a matching helper.
export function helperBuild(root=join(import.meta.dirname,'..')) {
    const bundled=existsSync(join(root,'project-backend.txt')) || root.endsWith('/Contents/Resources');
    return moduleDigest(root,[
        ...['collector','controller','launch','performance','private','publish','review']
            .map(name=>'DiagnosticsCollector/'+name+'.mjs'),
        'Backend/diagnostics.mjs','Backend/evidence.mjs','Backend/phone-policy.mjs',
        'scripts/diagnostics.mjs','scripts/performance.mjs','scripts/report.mjs','docs/reviewer.md',
        ...(bundled ? ['observer.json','node-path.txt','project-backend.txt'] : []),
    ]);
}

// Compare the loaded helper, its on-disk copy and the working checkout.
// Do this before a managed start, never on a call or recovery request.
export function checkBackendBuild(expected, live) {
    const project=existsSync(location) ? readFileSync(location,'utf8') : packagedBackend;
    requireOK(existsSync(join(project,'server.mjs')),'project-backend-missing');
    let current=false;
    try {
        current=backendBuild(project)===expected && backendBuild(packagedBackend)===expected
            && (!live || live.build===expected);
    } catch { /* Missing, linked or unreadable input is never a match. */ }
    requireOK(current,'backend-build-mismatch');
}

// Never substitute an empty Diagnostics enrollment store for the normal simulator server.
export function backendPlan(profile) {
    const phones=profile.mode==='phone';
    if (!phones && profile.ports[0]===8787) {
        requireOK(profile.ports.join(',')==='8787,7880,7882','invalid-ports');
        const backend=existsSync(location) ? readFileSync(location,'utf8') : packagedBackend;
        requireOK(existsSync(join(backend,'package.json')) && existsSync(join(backend,'start.mjs'))
            && existsSync(join(backend,'node_modules/livekit-server-sdk')),'project-backend-missing');
        return {backend,terminal:true};
    }
    // Custom ports are for disposable experiments and recovery of older sessions.
    return {backend:packagedBackend,terminal:false};
}

export async function preflightBackend(profile) {
    const plan=backendPlan(profile);
    if (profile.mode==='phone') {
        requireOK(phoneAddresses().includes(profile.host),'private-phone-address');
        await available(profile.ports[0],false,profile.host);
        return plan;
    }
    await Promise.all([available(profile.ports[0]),
        available(profile.ports[1]),available(profile.ports[2],true)]);
    return plan;
}

export async function startBackend(root,profile,onExit,arm) {
    const phones=profile.mode==='phone';
    const socket=join(root,'approval.sock');
    const live=await local(socket,{action:'status'},1000).catch(error=>{
        requireOK(['ENOENT','ECONNREFUSED'].includes(error.code),'backend-status-unavailable');
        return null;
    });
    requireOK(!live,'already-running-use-attach');
    const {backend,terminal}=await preflightBackend(profile);
    if (existsSync(socket)) { requireOK(lstatSync(socket).isSocket()); unlinkSync(socket); }
    const service=terminal ? undefined : directory(join(root,phones?'phones':'simulator'));
    if (phones) {
        try { phoneDeployment(service,profile.ports[0],profile); }
        catch { requireOK(false,'configure-phone-service'); }
    }
    const executable=profile.executable || process.env.SECURECOM_LIVEKIT_BIN ||
        [join(backend,'private/bin/livekit-server'),'/opt/homebrew/bin/livekit-server','/usr/local/bin/livekit-server'].find(existsSync);
    if (!phones) requireOK(executable?.endsWith('/livekit-server') && existsSync(executable),'select-livekit-server');
    const env={PATH:process.env.PATH,SC_MANAGED_BY_APP:'1',...(arm?{SC_ARM:JSON.stringify(arm)}:{}),HOME:process.env.HOME,SC_CONTROL:root,
        ...(terminal?{SC_SIMULATOR_PROFILE:profile.enrollment??'default'}:{SC_SERVICE_DIR:service,SC_PORTS:profile.ports.join(',')}),
        ...(phones?{SC_BIND:profile.host,SC_APPROVAL_ORIGIN:profile.approval}:{}),
        SECURECOM_LIVEKIT_BIN:executable};
    const child=spawn(process.execPath,['start.mjs',...(phones?['phones']:[])],
        {cwd:backend,env,stdio:'ignore',detached:true});
    child.once('exit',onExit);
    child.once('error',onExit);
    child.unref();
    for (let i=0;i<60 && child.exitCode===null;i++) {
        await delay(200);
        const status=await local(socket,{action:'status'},1000).catch(()=>null);
        if (status?.ready) return status;
    }
    if (child.exitCode===null && child.pid) child.kill();
    requireOK(false,'backend-unavailable');
}
