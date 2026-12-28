import { execFile } from 'node:child_process';
import { promisify } from 'node:util';
import { accessSync, constants, existsSync, lstatSync, readFileSync, realpathSync } from 'node:fs';
import { isAbsolute, join } from 'node:path';
import { setTimeout as sleep } from 'node:timers/promises';
import { digest, requireOK } from './private.mjs';
import { backendPlan } from './launch.mjs';
import { backendBuild } from '../Backend/diagnostics.mjs';

const execute=promisify(execFile);
export const bundle='com.ymangt.SecureCom';
export const variants=['developer','instrumented','standard','optimizedDeveloper'];
export function simulatorImage(app) {
    const debug=join(app,'SecureCom.debug.dylib');
    const binary=existsSync(debug)?debug:join(app,'SecureCom');
    return digest(readFileSync(binary));
}

// A build failure or missing installation must never trigger an uninstall or reset.
export async function prepare(adapter,profile,ensureIdle) {
    requireOK(variants.includes(profile.variant) && profile.mode==='simulator' && profile.deviceHub
        && profile.A && profile.B && profile.A!==profile.B && profile.ports[0]===8787,'invalid-variant');
    const script=join(backendPlan(profile).backend,'..','scripts','build-simulator-variant.sh');
    const {stdout}=await execute('/bin/bash',[script,profile.variant],{timeout:540000})
        .catch(()=>requireOK(false,'variant-build'));
    const app=stdout.trim();
    const build=simulatorImage(app);
    const manifest=JSON.parse(readFileSync(join(app,'../../../../manifest.json'),'utf8'));
    requireOK(manifest.app.variant===profile.variant && manifest.app.image===build
        && manifest.app.platform==='iphonesimulator','variant-build');
    requireOK(manifest.inputs.backend===backendBuild() && manifest.inputs.node===process.versions.node,
        'backend-build-mismatch');
    const keys=[profile.A,profile.B];
    const prior=await Promise.all(keys.map(async key=>{
        const device=await adapter.boot(key);
        return adapter.check('simulator',key,device);
    })).catch(()=>requireOK(false,'install-first'));
    await ensureIdle();
    await Promise.allSettled(keys.map(async (key,i)=>{
        if (prior[i].running) await adapter.run('simctl','terminate',key,bundle);
        if (prior[i].build!==build) await adapter.run('simctl','install',key,app);
        const check=await adapter.check('simulator',key);
        requireOK(check.build===build && !check.running,'install-mismatch');
    })).then(results=>requireOK(results.every(r=>r.status==='fulfilled'),'install-mismatch'));
    return build;
}

// Source runs may discover a local AXe. A packaged helper can use only its
// explicit policy, even if an environment override or PATH points elsewhere.
export function observer(root=join(import.meta.dirname,'..'), candidate=process.env.SC_AXE_BIN) {
    const config=join(root,'observer.json');
    const invalid=()=>requireOK(false,'observer-policy');
    let path, sha;
    try {
        if (existsSync(config)) {
            const file=lstatSync(config);
            if (!file.isFile() || file.size>8192) invalid();
            const policy=JSON.parse(readFileSync(config));
            if (policy.disabled===true && Object.keys(policy).length===1) return;
            ({path,sha}=policy);
            if (Object.keys(policy).length!==2 || !isAbsolute(path) || !/^[a-f0-9]{64}$/.test(sha)) invalid();
        } else {
            if (root.endsWith('/Contents/Resources') || existsSync(join(root,'project-backend.txt')) ||
                !existsSync(join(root,'.node-version')) || !existsSync(join(root,'DiagnosticsMac/Package.swift'))) invalid();
            path=[candidate,'/opt/homebrew/bin/axe','/usr/local/bin/axe'].find(x=>x && existsSync(x));
            if (!path) return;
            path=realpathSync(path);
        }
    } catch { invalid(); }
    // Check identity again before each invocation. Avoid re-reading a large
    // executable on every screen sample when its inode and metadata agree.
    let last;
    function executable() {
        try {
            const stat=lstatSync(path,{bigint:true});
            if (!stat.isFile() || path!==realpathSync(path)) invalid();
            accessSync(path,constants.X_OK);
            const identity=[stat.dev,stat.ino,stat.size,stat.mtimeNs,stat.ctimeNs,stat.mode].join(':');
            if (identity!==last && sha && digest(readFileSync(path))!==sha) invalid();
            last=identity;
            return path;
        } catch { invalid(); }
    }
    executable();
    return {path,sha,executable};
}

// Never persist an accessibility tree, user-provided text, PID, screenshot or device ID.
export function classify(tree,pid,controls=new Set()) {
    const root=tree.find(x=>x.type==='Application' && x.pid===pid);
    if (!root) return ['away'];
    const states=new Set();
    function visit(item) {
        for (const label of [item.AXLabel,item.AXValue]) {
            if (typeof label!=='string') continue;
            // Only these fixed control names can cross the private test bridge.
            // They never enter a saved sample.
            if (item.enabled!==false) {
                if (/^Start call with (John|Mark)$/.test(label)) controls.add('start');
                if (label==='Approve') controls.add('approve');
                if (label==='Decline') controls.add('decline');
                if (label==='Join Audio') controls.add('join');
                if (label==='Hang Up') controls.add('hangup');
            }
            if (/^Start call with (John|Mark)$/i.test(label) && item.enabled!==false) states.add('ready');
            if (label==='Approve') states.add('approve');
            if (label==='Join Audio') states.add('join');
            if (/^(Hang up|End call|Cancel( call)?|Decline|Withdraw)$/i.test(label)) states.add('active');
            // Only the current, authorized call heading establishes observed Live.
            // An audio subtitle can outlast the approval state.
            if (label===item.AXLabel && /^Live with (John|Mark)$/.test(label) &&
                (!item.AXUniqueId || item.AXUniqueId==='call-heading')) states.add('live');
            if (/^(Your mic is on|Mic on|Microphone on)/i.test(label)) states.add('mic');
            if (/^Mic off · Waiting for peer audio/i.test(label)) states.add('paused');
            if (/^Mic on · Checking incoming audio/i.test(label)) states.add('checking');
            if (/^Call ended|^Call canceled|^Call declined/i.test(label)) states.add('ended');
        }
        item.children?.forEach(visit);
    }
    visit(root);
    return [...states].sort();
}

export function cpuMillis(value) {
    const parts=value.split(':').map(Number);
    if (parts.some(n=>!Number.isFinite(n))) return;
    return Math.round(parts.reduce((acc,v)=>acc*60+v,0)*1000);
}

// Called only by the paired release driver after it closes the timing window.
// The project status reader uses the same local config as the simulator backend.
// Do not inherit SC_STATUS_DIR or persist service output, errors or identifiers.
export async function providerSnapshot(run, status, read=async timeout=>{
    const {backend}=backendPlan(run.profile);
    const {stdout}=await execute(process.execPath,[join(backend,'demo-status.mjs')],
        {cwd:backend,env:{},timeout,killSignal:'SIGKILL',maxBuffer:4096});
    return stdout.trim();
}, budget=12000) {
    const node=run.launches.find(l=>l.source==='N');
    if (!node?.boot || !node.launch || !node.epoch || run.launches.filter(l=>l.source==='N').length!==1) return;
    const matches=s=>s?.ready && s.phones===false && s.port===8787 && s.enrollment===run.profile.enrollment
        && s.callRunning===false && s.boot===node.boot && s.active?.run===run.run &&
        s.active.launch===node.launch && s.active.epoch===node.epoch;
    const deadline=performance.now()+budget;
    let last;
    while (!run.stop && !run.retired && performance.now()<deadline) {
        if (!matches(await status())) return;
        const timeout=Math.floor(deadline-performance.now());
        if (timeout<1) break;
        const start=Date.now();
        const text=await read(Math.min(timeout,6500)).catch(()=>null);
        const match=/^Rooms: (\d+) \| Participants: (\d+) \| Active microphones: (\d+)$/.exec(text);
        if (!matches(await status())) return;
        last=undefined;
        if (match) {
            const [rooms,participants,microphones]=match.slice(1).map(Number);
            last={start,at:Date.now(),epoch:node.epoch,rooms,participants,microphones};
            if (!rooms && !participants && !microphones) return last;
        }
        await sleep(Math.min(500,Math.max(0,deadline-performance.now())));
    }
    return last;
}

export class Monitor {
    constructor(run) {
        this.run=run;
        this.axe=observer();
        this.data={version:1,liveHeading:true,run:run.run,variant:run.profile.variant,observer:!!this.axe,segments:[]};
        this.remaining=40000;
        this.channels=new Map();
    }
    // The regression driver reuses the same sanitized observation. Reserve
    // the gap before a control action, never competing with an in-flight read.
    // A lost driver cannot suspend sampling indefinitely.
    observation({source,operation,after,version,control,transition}) {
        const channel=this.channels.get(source);
        if (!channel || !channel.active()) return {};
        if (operation==='release') {
            if (channel.reserved!==undefined && version===channel.reserved) {
                if (transition===true) this.transitionUntil=performance.now()+2500;
                channel.heldUntil=0;
                channel.latest=undefined;
                channel.reserved=undefined;
            }
            return {};
        }
        const hit=channel.latest;
        if (channel.heldUntil>performance.now() || !hit || hit.request<after ||
            hit.until>Date.now() || Date.now()-hit.until>1800) return {};
        if (operation==='reserve') {
            if (channel.reading || version!==hit.version || !hit.controls.includes(control)) return {};
            channel.reserved=version;
            channel.heldUntil=performance.now()+(control==='switcher'?18000:6000);
        }
        return hit;
    }
    readDelay(sample,misses) {
        if (misses) return 350*misses;
        const states=sample.states??[];
        if (states.includes('live') || states.includes('away')) return 330;
        // During the brief path to Live, spend less time asleep between
        // consecutive queries. Never overlap reads or change quality bounds.
        if (performance.now()<this.transitionUntil &&
            (states.includes('mic') || states.includes('paused'))) return 60;
        return 220;
    }
    async screen(sample,key,pid,active,channel) {
        channel.reading=true;
        sample.request=Date.now();
        const start=performance.now();
        try {
            const {stdout}=await execute(this.axe.executable(),['describe-ui','--udid',key],{timeout:4200,killSignal:'SIGKILL',maxBuffer:2097152});
            if (!active()) return;
            const controls=new Set();
            sample.states=classify(JSON.parse(stdout),pid,controls);
            if (sample.states.includes('live') && controls.has('hangup')) controls.add('switcher');
            sample.until=Date.now();
            sample.readMs=Math.round(performance.now()-start);
            if (Math.abs(sample.readMs-(sample.until-sample.request))>50) {
                delete sample.states;
                sample.unavailable=true;
                sample.failure='clock';
            } else if (!sample.states.includes('away')) {
                channel.latest={request:sample.request,until:sample.until,states:sample.states,
                    controls:[...controls],version:sample.request};
            } else channel.latest=undefined;
        } catch (error) {
            if (active()) {
                sample.unavailable=true;
                sample.readMs=Math.round(performance.now()-start);
                sample.failure=error.killed?'timeout':error instanceof SyntaxError?'decode':'observer';
            }
        } finally {
            channel.reading=false;
            if (sample.unavailable) channel.latest=undefined;
        }
    }
    async watch(l,key,pid,start) {
        const segment={source:l.source,epoch:l.epoch,build:l.expectedBuild,start,samples:[]};
        this.data.segments.push(segment);
        let screen;
        const active=()=>!this.data.measurementEnd && !segment.processLost && !this.run.stop && !this.run.retired && Date.now()<this.run.until && !l.withheld;
        const channel={active,heldUntil:0,reading:false};
        this.channels.set(l.source,channel);
        let misses=0;
        while (active()) {
            if (this.remaining--<=0) { this.data.truncated=true; return; }
            const sample={at:Date.now()};
            try {
                const {stdout}=await execute('/bin/ps',['-p',String(pid),'-o','time=,rss=,comm='],{timeout:1800});
                const match=stdout.trim().match(/^([\d:.]+)\s+(\d+)\s+.*\/SecureCom\.app\/SecureCom$/);
                if (!match) throw Error();
                sample.cpuMs=cpuMillis(match[1]);
                sample.rssKiB=Number(match[2]);
            } catch {
                if (active()) segment.processLost=Date.now();
                return;
            }
            if (!active()) return;
            segment.samples.push(sample);
            if (!this.axe) { await sleep(1000); continue; }
            // One outstanding UI read per launch. Keep sampling process CPU
            // during a slow accessibility call, including the rejoin window.
            if (!screen && performance.now()>=channel.heldUntil) {
                screen=this.screen(sample,key,pid,active,channel).then(()=>{
                    misses=sample.unavailable?Math.min(3,misses+1):0;
                    return sleep(this.readDelay(sample,misses));
                }).finally(()=>{ screen=undefined; });
            }
            if (screen) await Promise.race([screen,sleep(500)]);
            else await sleep(200);
        }
    }
}
