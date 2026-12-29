// The same closed vocabulary gates Node emission and offline import. Never echo bad input.
const words = list => new Set(list.trim().split(/\s+/));
const common = words('begin end onset cutoff marker binding');
const appOnly = words(`
    challenge signatureBytes scene unlock installation eligibility storage restoredEnd
    tap intent refused operation completed failed discarded cancel wait resume skipped
    send response transport decoded applied stale render face key signature revalidate
    callReady pauseTrigger watch readiness prepare roomInit firstProgress stopInput peerPause peerResume engineWait engineSwitch firstPackets transmitCutoff
    audioIntent permission connect input publish sample incoming outgoing reconnect disconnected
    suspend worker disconnect engine stopped routeChange interruption path`);
const serverOnly = words(`receipt finish aborted reply reject decision auth revoked created issued consumed verification approved
    snapshot cleanupStart cleanupProvider cleanupWait cleanupResult remove delete open roomWait roomReady
    presence audioRenewed tokenIssue shutdown drained profile`);
const attemptReasons = {
    approvalSubmission: ['submitted','failure'],
    authorityResult: ['confirmed','denied','unknown','expired'],
    recordVerification: ['success','failure'],
    handshake: ['started','confirmed','failure'],
    bilateralAccept: ['success'],
    attemptCanceled: ['canceled','expired','timeout','failure'],
    audioOff: ['confirmed'],
};
const newServer = words('recordServed relay');
const historicRoutes = words('call register challenge approve hangup token state calibrate other');
const routes = words('call challenge approve approvalRecord relayPush relayPull hangup token state calibrate other');
export const recordedRoute = path => routes.has(path) ? path : 'other';
const baseFields = words('v run epoch source seq wall ms kind op call reason');
const serviceFields = new Set([...baseFields,'link','label','req','route','slot']);

function validAttempt(e) {
    if (!e.call || !e.op || !attemptReasons[e.kind].includes(e.reason)) return false;
    const allowed = new Set(baseFields);
    if (e.kind === 'recordVerification') {
        if (!e.slot) return false;
        allowed.add('slot');
    }
    if (e.kind === 'attemptCanceled') allowed.add('deadline');
    if (e.kind === 'audioOff') {
        if (e.mic !== false || e.live !== false || e.running !== false) return false;
        for (const field of ['mic','live','running']) allowed.add(field);
    }
    return Object.keys(e).every(k=>allowed.has(k));
}

function validServiceObservation(e) {
    if (!e.op || !e.call || !e.slot || !e.link) return false;
    if (e.link === 'linked' ? !e.label || !e.req : (e.label || e.req)) return false;
    if (e.kind === 'recordServed') return e.route==='approvalRecord' && e.reason==='success' &&
        Object.keys(e).every(k=>serviceFields.has(k));
    if (e.route === 'relayPush' ? !['queued','retry'].includes(e.reason)
        : e.route !== 'relayPull' || !['idle','delivered'].includes(e.reason)) return false;
    return (e.reason==='idle' ? e.bytes===0 : e.bytes>=1 && e.bytes<=8192) &&
        e.count>=0 && e.count<=65536 && Object.keys(e).every(k=>serviceFields.has(k) || k==='bytes' || k==='count');
}
const signatures = 'pending verified invalid missing expired unavailable notChecked';
const enums = {
    source: 'A B N', label: 'A B', mode: 'node fixture simulator phone',
    link: 'linked invalid missing mismatch', required: signatures, optional: signatures,
    peerRequired: signatures, peerOptional: signatures,
    termination: 'canceled declined withdrew hungUp invitationExpired approvalExpired reconnectExpired',
    reason: `register start approve end retry retryStop join poll foreground background inactive active
        invalidBinding storage keyUnavailable unsupportedDevice faceIDRequired lockedOut passcodeRequired
        biometryUnavailable canceled generation revision busy unavailable denied stale timeout offline
        decode unknown started success failure missing restored pending saved absent simulator required optional
        session registration submitted automatic explicit cleared connected unconfirmed confirmed
        completedSuspension recommendation speaker builtIn bluetooth wired other wifi cellular unsatisfied began ended waiting
        rejection failed expired replay unknownChallenge approved shutdown cloud loopback remote attached privacy change heartbeat interrupted`,
};
const numeric = new Set('v seq wall ms op drops status bytes count generation revision attempt mark track streams packets sampleUs durationMs slot deadline retryMs'.split(' '));
const flags = new Set('mic live granted ended removal closure fresh intent running input local peer'.split(' '));
const patterns = { run: /^[a-f0-9]{32}$/, epoch: /^[a-f0-9]{32}$/, req: /^[a-f0-9]{24}$/,
    challenge: /^[a-f0-9]{24}$/, appliedRequest: /^[a-f0-9]{24}$/, call: /^[a-f0-9]{24}$/, build: /^[a-f0-9]{64}$/, imageUUID: /^[a-f0-9]{32}$/, version: /^\d{1,5}(\.\d{1,5}){0,3}$/, os: /^\d{1,3}(\.\d{1,3}){1,3}$/ };
export function valid(e) {
    if (!e || typeof e !== 'object' || Array.isArray(e)) return false;
    if (e.status != null && (e.status < 100 || e.status > 599)) return false;
    if (e.slot != null && ![1,2].includes(e.slot)) return false;
    if (e.kind === 'begin' && e.mode !== 'fixture' && (e.mode === 'node') !== (e.source === 'N')) return false;
    if (e.v !== 1 && e.v !== 2) return false;
    if (e.v===1 && e.termination==='invitationExpired') return false;
    const attempt = e.v===2 && Object.hasOwn(attemptReasons,e.kind);
    const observation = e.v===2 && newServer.has(e.kind);
    const server = e.source === 'N';
    if (!common.has(e.kind) && !(server ? serverOnly.has(e.kind) || observation : appOnly.has(e.kind) || attempt)) return false;
    if ((observation && !validServiceObservation(e)) || (attempt && !validAttempt(e))) return false;
    if (e?.kind === 'begin' && (!e.build || !e.os || !e.mode)) return false;
    if (e?.kind !== 'begin' && (e?.build || e?.os || e?.mode || e?.imageUUID || e?.version)) return false;
    if (e?.kind === 'marker' && !e.mark) return false;
    if (e?.kind === 'end' && e.drops === undefined) return false;
    if (e?.kind === 'send' && (!e.req || !e.route || e.source === 'N')) return false;
    if (e?.kind === 'receipt' && (!e.route || !e.link || e.source !== 'N')) return false;
    return !!(e.seq > 0 && e.wall > 0 && e.ms >= 0 && e.run && e.epoch && e.source)
        && Object.entries(e).every(([k, x]) => {
            if (k === 'kind') return typeof x === 'string';
            if (k === 'route') return (e.v===1 ? historicRoutes : routes).has(x);
            if (k === 'reason' && observation) return true;
            if (flags.has(k)) return typeof x === 'boolean';
            if (numeric.has(k)) return (['ms','sampleUs','durationMs'].includes(k) ? Number.isFinite(x) : Number.isSafeInteger(x))
                && x >= 0 && x <= Number.MAX_SAFE_INTEGER;
            if (typeof x !== 'string') return false;
            if (Object.hasOwn(patterns, k)) return patterns[k].test(x);
            return Object.hasOwn(enums, k) && enums[k].split(/\s+/).includes(x);
        });
}
export function exchanges(events) {
    const requests = new Map();
    for (const e of events) if (e.req) {
        if (!requests.has(e.req)) requests.set(e.req, []);
        requests.get(e.req).push(e);
    }
    return [...requests.values()].map(group => {
        const only = kind => {
            const found = group.filter(e => e.kind === kind);
            return found.length === 1 ? found[0] : undefined;
        };
        const send = only('send'), receipt = only('receipt'), reply = only('reply');
        const response = only('response'), transport = only('transport');
        const unique = ['response','transport','reply','decision','approved','reject','auth','decoded','snapshot','relay','recordServed']
            .every(kind => group.filter(e => e.kind === kind).length <= 1);
        const effect = only('approved'), rejection = only('reject');
        const target = ['approve','approvalRecord','relayPush','relayPull','challenge','hangup','token']
            .includes(send?.route) ? send.call : undefined;
        const observed = only('recordServed') ?? only('relay');
        const auth = only('auth'), consumed = only('consumed'), decision = only('decision');
        // Preserve the historical reader. A v2 approval needs a causal chain
        // in one run, even if the client lost the reply after acceptance.
        const approval = !effect || receipt?.v!==2 || (send?.route==='approve' && target &&
            effect.call===target && decision?.call===target && consumed?.call===target && auth?.slot &&
            auth.seq < consumed.seq && consumed.seq < decision.seq);
        const linked = !!(approval && unique && !(response && transport) && !(effect && rejection)
            && (!observed || (target && auth?.slot === observed.slot && auth.seq < observed.seq && !rejection))
            && group.every(e=>e.run===send?.run && e.v===send?.v)
            && (!response || response.seq > send?.seq) && (!reply || reply.seq > receipt?.seq)
            && (!transport || transport.seq > send?.seq)
            && (!only('decoded') || only('decoded').seq > response?.seq)
            && group.every(e => e.source !== 'N' || ((!e.label || e.label === send?.source)
                && (!e.link || e.link === 'linked')
                && (e.kind === 'receipt' || e.seq > receipt?.seq)
                && (!reply || !['auth','decision','approved','reject','snapshot','relay','recordServed'].includes(e.kind) || e.seq < reply.seq)))
            && (!target || group.every(e => !e.call || e.call === target))
            && (!effect || (effect.seq > decision?.seq && (!reply || effect.seq < reply.seq) && decision?.required === 'verified'))
            && (!response || !reply || reply.status === response.status)
            && send && receipt && receipt.link === 'linked' && send.route === receipt.route && send.source === receipt.label
            && group.every(e => e.route === send.route && (e.source === 'N'
                ? e.epoch === receipt.epoch && e.op === receipt.op : e.epoch === send.epoch && e.source === send.source)));
        return { group, send, receipt, reply, response, transport, linked,
            decision: linked ? decision : undefined, reject: linked ? only('reject') : undefined };
    });
}
