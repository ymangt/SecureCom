// Cross-check UI checkpoints and local observations against independent
// simulator permission, service, provider and socket observations. This is
// local test evidence only. Do not import external traces as test verdicts.
import assert from 'node:assert/strict';
import {existsSync,readFileSync,readdirSync} from 'node:fs';
import {join} from 'node:path';
import {merge} from './diagnostics.mjs';

// Only used with the disposable service. Keep short probes in memory, never
// write the responses, include matches in an error or inspect real profiles.
export function privacyCheck() {
    const fields=['callID','challengeID','nonce','payload','spki','mlDsaSignature','data','mlDsaPublicKey'];
    const probes=new Set(), sampled=new Set();
    return {
        observe(reply) {
            for (const key of fields) {
                const text=reply[key];
                if (typeof text==='string' && text.length>=24) {
                    sampled.add(key);
                    probes.add(text.slice(0,24));
                    probes.add(text.slice(-24));
                }
            }
        },
        verify(epochs,action) {
            const early=['hold-challenge','hold-submit'].includes(action);
            const expected=['callID','challengeID','nonce','payload','mlDsaPublicKey'];
            if (!early) expected.push('spki','mlDsaSignature');
            if (!early && action!=='pending-end') expected.push('data');
            assert(expected.every(key=>sampled.has(key)) && epochs.length>0,'Missing privacy probes or recordings');
            for (const epoch of epochs) {
                const text=epoch.replaceAll('\\/','/');
                if (/SecureCom approval v3|Bearer |BEGIN .*PRIVATE KEY|X-SC-Observation|https?:\/\/127\.0\.0\.1/i.test(text) ||
                    [...probes].some(probe=>text.includes(probe))) {
                    assert.fail('Sensitive input in disposable call evidence');
                }
            }
        }
    };
}

export function verifyResponses(action, requests, statuses) {
    if (action==='fresh') assert.equal(requests.length,0,'Unexpected traffic during fresh setup. Close other lab apps.');
    const counts={};
    for (const {route,status} of requests) {
        // Deliberately held responses and locally cancelled reads have no
        // final HTTP status. Their effects are checked against the service.
        if (status===undefined) continue;
        counts[status]=(counts[status]??0)+1;
        if (status===200 || status===204) continue;
        if (status===409 && (['relayPull','hangup'].includes(route) || (action==='enroll' && route==='state'))) continue;
        if (status===503 && action==='offline-end' && route==='hangup') continue;
        assert.fail('Unexpected service response '+status+' for '+route+'. Check for other lab apps.');
    }
    assert.deepEqual(counts,statuses);
    if (action==='overlap') {
        const dropped=requests.filter(row=>row.disconnected);
        assert.equal(dropped.length,1);
        const [lost]=dropped;
        assert(lost.route==='relayPull' && ['A','B'].includes(lost.source) && lost.status===undefined);
        assert(Number.isFinite(lost.waitMs) && lost.waitMs>=5999);
        const pulls=requests.filter(row=>row.route==='relayPull' && row.source===lost.source);
        const pending=requests.filter(row=>row.pending);
        assert.equal(pulls[0],lost);
        assert(pending.length>0 && pending.length<=6);
        for (const [i,row] of pending.entries()) {
            assert.equal(pulls[i+1],row);
            assert.equal(row.status,409);
            assert(pulls[i+2]?.time-row.time>=1000, 'Reader retried before Retry-After');
        }
        const recovered=pulls[pending.length+1];
        assert.equal(recovered.status,200);
        assert(recovered.time>=lost.time+lost.waitMs);
        assert(requests.some(row=>row.route==='relayPush' && row.status===200));
    }
}

// A cold launch may restore a previous end marker. No action on that ID
// is permitted. Require an independently linked, empty first state read
// before any new intent, and keep every later event scoped to this call.
export function verifyStartup(phone, service, call, managed=false) {
    // Only a launch with a collection ticket records onset, synchronously
    // between begin and restoration. An attachment cannot prove cold startup.
    assert.equal(phone.filter(e=>e.kind==='onset').length,managed?1:0);
    if (managed) {
        const [begin,onset]=phone;
        assert(begin.kind==='begin' && !begin.call && onset?.kind==='onset');
        assert(onset.source===begin.source && onset.reason==='started');
        const fields=['v','run','epoch','source','seq','wall','ms','kind','reason'];
        assert(Object.keys(onset).every(k=>fields.includes(k)));
    }
    const prior=phone.filter(e=>e.kind==='restoredEnd');
    const current=e=>!e.call || e.call===call;
    if (!prior.length) {
        assert(phone.every(current));
        return false;
    }
    const [old]=prior;
    const index=managed?2:1;
    assert(prior.length===1 && old===phone[index] && phone[0].kind==='begin' && !phone[0].call);
    assert(old.call && old.call!==call && ['canceled','declined','withdrew','hungUp'].includes(old.termination));
    const read=phone.findIndex(e=>e.kind==='applied');
    assert(read>index && phone.slice(read).every(current));
    const applied=phone[read], req=applied.appliedRequest;
    const empty=e=>!e.call && e.ended===false && e.granted===false;
    assert(req && empty(applied));
    const startup=phone.slice(index+1,read);
    for (const e of startup) {
        if (e.call) {
            assert(e.call===old.call && (e.kind==='scene' ||
                (e.kind==='render' && e.mic===false && e.live===false && e.fresh===false)));
        } else assert(['installation','scene','cancel','path','send','response','decoded'].includes(e.kind));
    }
    const io=startup.filter(e=>['send','response','decoded'].includes(e.kind));
    assert.deepEqual(io.map(e=>e.kind),['send','response','decoded']);
    assert(io.every(e=>e.req===req && e.route==='state'));
    assert(io[1].status===200 && io[1].reason==='success' && empty(io[2]));
    const created=service.findIndex(e=>e.kind==='created' && e.call===call);
    assert(created>=0);
    const linked=service.slice(0,created).filter(e=>e.req===req);
    assert.deepEqual(linked.map(e=>e.kind),['receipt','auth','reply','finish']);
    assert(linked.every(e=>!e.call && e.route==='state' && e.label===old.source && e.link==='linked'));
    assert.equal(linked[2].status,200);
    return true;
}

export function verifyMicrophoneSettings(permission, samples) {
    assert(['grant','revoke','reset'].includes(permission));
    const expected={grant:'2',revoke:'0',reset:'absent'}[permission];
    assert.deepEqual(samples,[expected,expected]);
}

// Require explicit zeroes. Omitting a service observation must not look
// like a successful shutdown. An idle changes watch may outlive the call.
export function verifyCallService({action,state,activity,media,routeCounts,traffic,statuses}) {
    assert.deepEqual(state,{count:0,running:false,granted:false});
    assert.deepEqual(media,{open:0,issue:0,end:0,tcp:0,udp:0});
    assert(activity && Number.isSafeInteger(activity.watchers) &&
        activity.watchers>=0 && activity.watchers<=2);
    const {watchers,...effects}=activity;
    assert.deepEqual(effects,{presence:0,pulls:0,queuedBytes:0,issuing:0,uncertain:0});
    assert(traffic && Array.isArray(traffic.requests));
    for (const key of ['renew','session','setupLinks']) assert.equal(traffic[key],0);
    for (const key of ['peak','withheld']) assert(Number.isSafeInteger(traffic[key]) && traffic[key]>=0);

    const counts={};
    let links=0, previous=0;
    for (const {route,time,source} of traffic.requests) {
        assert(['call','state','directory','changes','challenge','approve','approvalRecord',
            'relayPush','relayPull','hangup','calibrate'].includes(route),'Unexpected call route');
        assert(Number.isFinite(time) && time>=previous);
        previous=time;
        if (source!==undefined) {
            assert(source==='A' || source==='B');
            links++;
        }
        counts[route]=(counts[route]??0)+1;
    }
    assert.deepEqual(counts,routeCounts);
    assert(counts.state>=2 && counts.directory>=2 && watchers<=(counts.changes??0));
    assert.equal(traffic.links,links);
    verifyResponses(action,traffic.requests,statuses);
    if (action==='offline-end') {
        const ends=traffic.requests.filter(row=>row.route==='hangup');
        assert(ends.length>=3 && traffic.offline===ends.length-1);
        assert(ends.slice(0,-1).every(row=>row.status===503));
        assert.equal(ends.at(-1).status,200);
    } else if (Object.hasOwn(traffic,'offline')) {
        // Older observations predate the offline fault injection.
        assert.equal(traffic.offline,0);
    }
}

export function verifyCallAttempt(root) {
    const proof=JSON.parse(readFileSync(join(root,'external.json'),'utf8'));
    verifyCallService(proof);
    const {variant,action,permission,first,approval,routeCounts:routes,initial,final,traffic}=proof;
    assert([first,approval].every(name=>['John','Mark'].includes(name)));
    const pending=action==='pending-end', held=action==='withhold', expires=action==='expire';
    const challenge=action==='hold-challenge', submit=action==='hold-submit', relay=action==='hold-relay';
    const early=challenge || submit, lost=action==='lost-approval', offline=action==='offline-end';
    assert(pending || held || expires || early || relay || lost || offline || ['end','large-end','collected','overlap'].includes(action));
    const attempts=pending || early ? 1 : 2;
    const approvalsExpected=challenge?0:attempts;
    const negotiating=!early && !pending;
    verifyMicrophoneSettings(permission,initial);
    verifyMicrophoneSettings(permission,final);
    assert.equal(routes.call,1);
    assert.equal(routes.challenge,attempts);
    assert.equal(routes.approve??0,approvalsExpected);
    assert.equal(routes.approvalRecord??0,early?0:attempts**2);
    assert.equal(traffic.withheld>0,held || relay || early);
    assert.equal(traffic.lost??0,lost?1:0);
    assert(traffic.peak<=2*65536 && (traffic.peak>0)===negotiating);
    assert.equal(routes.relayPush??0,!negotiating?0:relay?1:5);
    assert(!negotiating?!routes.relayPull:routes.relayPull>=(relay?1:5));
    if (offline) {
        assert(existsSync(join(root,first+'-0-restored')));
    } else assert(expires ? (routes.hangup??0)<=2 : routes.hangup===1);
    for (const name of ['John','Mark']) {
        assert(existsSync(join(root,name+'-0-ready')) && existsSync(join(root,name+'-0-off')));
        assert.equal(existsSync(join(root,name+'-0-checked')),negotiating);
        assert.equal(existsSync(join(root,name+'-0-approved')),!early && name===approval);
    }

    const folder=join(root,'observations'), files=readdirSync(folder);
    const summary={variant,action,permission,first,approval,
        pushes:routes.relayPush??0,pulls:routes.relayPull??0,peak:traffic.peak,held:traffic.withheld};
    if (['standard','instrumented'].includes(variant) && action!=='collected') {
        // These cases deliberately launch without any diagnostic invitation.
        assert.equal(files.length,0);
        assert.equal(traffic.links,0);
        return {...summary,capture:'off'};
    }
    if (action==='collected') {
        assert.equal(variant,'instrumented');
        assert(existsSync(join(root,'transferred')));
    } else {
        // The offline verifier can also replay archived Optimized Developer evidence.
        assert(['developer','optimizedDeveloper'].includes(variant));
    }
    assert.equal(files.length,3);
    assert(traffic.links>0);
    const data=merge(files.map(f=>readFileSync(join(folder,f),'utf8')));
    const events=data.files.flat();
    const {attempts:report,approvals}=data.analysis;
    assert.equal(report.length,1);
    assert.deepEqual(data.manifest.sources.map(e=>e.source),['A','B','N']);
    assert(data.files.every(f=>f[0].v===2 && f.at(-1).kind==='end' && f.at(-1).drops===0 &&
        f.every((e,i)=>e.seq===i+1)));
    assert.equal(approvals.length,approvalsExpected);
    assert(approvals.every(e=>e.authority==='accepted'));
    if (lost) {
        assert.equal(approvals.filter(e=>e.client==='transport').length,1);
        assert.equal(events.filter(e=>e.kind==='authorityResult' && e.reason==='unknown').length,1);
    }
    assert(!events.some(e=>e.mic || e.running || e.live || e.input || e.route==='token' ||
        ['permission','roomInit','prepare','connect','engine','publish','audioIntent','audioRenewed',
            'open','roomReady','presence','tokenIssue','firstProgress','sample','outgoing','incoming'].includes(e.kind)));
    const [result]=report, label=name=>name==='John'?'A':'B';
    const service=data.files[2];
    assert.equal(service.find(e=>e.kind==='created')?.label,label(first));
    if (!challenge) assert.equal(service.find(e=>e.kind==='approved')?.label,label(approval));
    const ended=service.filter(e=>e.kind==='revoked');
    assert(ended.length===1 && ended[0].call===result.call);
    const interrupted=!negotiating || relay;
    assert.equal(result.verdict,interrupted?'incomplete':held?'one-sided':'bilateral');
    assert.equal(result.off,!interrupted);
    if (expires) assert.equal(ended[0].termination,'reconnectExpired');
    if (!negotiating) assert(!events.some(e=>['handshake','recordVerification','bilateralAccept','relay'].includes(e.kind)));
    const localExpiryMs=[];
    let maxBurst=0, restored=0;
    for (const row of result.endpoints) {
        const phone=events.filter(e=>e.source===row.source);
        assert(phone.some(e=>e.kind==='render' && e.mic===false && e.live===false));
        if (verifyStartup(phone,service,result.call,action==='collected')) restored++;
        const count=!negotiating && row.source!==label(approval)?0:1;
        assert.equal(phone.filter(e=>e.kind==='approvalSubmission').length,challenge?0:count);
        assert.equal(phone.filter(e=>e.kind==='authorityResult' && e.reason==='confirmed').length,early?0:count);
        if (interrupted) assert(!phone.some(e=>e.kind==='bilateralAccept'));
        const stop=phone.filter(e=>e.kind==='attemptCanceled');
        assert.equal(stop.length,count);
        if (count) {
            const [end]=stop;
            assert.equal(phone.filter(e=>e.kind==='audioOff' && e.seq>end.seq).length,2);
            assert.equal(end.reason,expires?'expired':'canceled');
            if (expires) {
                assert(Number.isSafeInteger(end.deadline) && end.wall>=end.deadline);
                localExpiryMs.push(end.wall-end.deadline);
            }
        }
        if (negotiating) {
            const accepted=!relay && (!held || row.source===label(first));
            assert.equal(row.accepted,accepted);
            assert.equal(phone.filter(e=>e.kind==='bilateralAccept').length,accepted?1:0);
            const times=traffic.requests.filter(e=>e.source===row.source &&
                ['relayPush','relayPull'].includes(e.route)).map(e=>e.time);
            assert(times.length>0);
            for (const t of times) maxBurst=Math.max(maxBurst,times.filter(at=>at>=t && at<t+10000).length);
        }
    }
    assert(maxBurst<=80);
    return {...summary,capture:'on',verdict:result.verdict,bothAttemptIntervals:result.off,
        restored,maxBurst,localExpiryMs,effects:data.analysis.effects.length,warnings:data.manifest.warnings.length};
}
