// The same closed vocabulary gates Node emission and offline import. Never echo bad input.
const kinds = new Set(`
    begin end onset cutoff marker challenge signatureBytes scene unlock installation eligibility storage binding restoredEnd
    tap intent refused operation completed failed discarded cancel wait resume skipped
    send response transport decoded applied stale render face key signature revalidate
    callReady pauseTrigger watch readiness prepare roomInit firstProgress stopInput peerPause peerResume engineWait engineSwitch firstPackets transmitCutoff
    audioIntent permission connect input publish sample incoming outgoing reconnect disconnected
    suspend worker disconnect engine stopped routeChange interruption path
    receipt finish aborted reply reject decision auth revoked created issued consumed verification approved
    snapshot cleanupStart cleanupProvider cleanupWait cleanupResult remove delete open roomWait roomReady
    presence audioRenewed tokenIssue shutdown drained profile
`.trim().split(/\s+/));
const serverOnly = new Set(`receipt finish aborted reply reject decision auth revoked created issued consumed verification approved
    snapshot cleanupStart cleanupProvider cleanupWait cleanupResult remove delete open roomWait roomReady
    presence audioRenewed tokenIssue shutdown drained profile`.split(/\s+/));
const common = new Set(['begin','end','binding','onset','cutoff','marker']);
const signatures = 'pending verified invalid missing expired unavailable notChecked';
const enums = {
    source: 'A B N', label: 'A B', mode: 'node fixture simulator phone',
    route: 'call register challenge approve hangup token state calibrate other',
    link: 'linked invalid missing mismatch', required: signatures, optional: signatures,
    peerRequired: signatures, peerOptional: signatures,
    termination: 'canceled declined withdrew hungUp approvalExpired reconnectExpired',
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
    if (!common.has(e?.kind) && serverOnly.has(e?.kind) !== (e?.source === 'N')) return false;
    if (e?.kind === 'begin' && (!e.build || !e.os || !e.mode)) return false;
    if (e?.kind !== 'begin' && (e?.build || e?.os || e?.mode || e?.imageUUID || e?.version)) return false;
    if (e?.kind === 'marker' && !e.mark) return false;
    if (e?.kind === 'end' && e.drops === undefined) return false;
    if (e?.kind === 'send' && (!e.req || !e.route || e.source === 'N')) return false;
    if (e?.kind === 'receipt' && (!e.route || !e.link || e.source !== 'N')) return false;
    return e?.v === 1 && e.seq > 0 && e.wall > 0 && e.ms >= 0 && e.run && e.epoch && e.source && kinds.has(e.kind)
        && Object.entries(e).every(([k, x]) => {
            if (k === 'kind') return true;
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
        const unique = ['response','transport','reply','decision','approved','reject','auth','decoded','snapshot']
            .every(kind => group.filter(e => e.kind === kind).length <= 1);
        const effect = only('approved'), rejection = only('reject');
        const target = ['approve','challenge','hangup','token'].includes(send?.route) ? send.call : undefined;
        const linked = !!(unique && !(response && transport) && !(effect && rejection)
            && (!response || response.seq > send?.seq) && (!reply || reply.seq > receipt?.seq)
            && (!transport || transport.seq > send?.seq)
            && (!only('decoded') || only('decoded').seq > response?.seq)
            && group.every(e => e.source !== 'N' || ((!e.label || e.label === send?.source)
                && (!e.link || e.link === 'linked')
                && (e.kind === 'receipt' || e.seq > receipt?.seq)
                && (!reply || !['auth','decision','approved','reject','snapshot'].includes(e.kind) || e.seq < reply.seq)))
            && (!target || group.every(e => !e.call || e.call === target))
            && (!effect || (effect.seq > only('decision')?.seq && (!reply || effect.seq < reply.seq) && only('decision')?.required === 'verified'))
            && (!response || !reply || reply.status === response.status)
            && send && receipt && receipt.link === 'linked' && send.route === receipt.route && send.source === receipt.label
            && group.every(e => e.route === send.route && (e.source === 'N'
                ? e.epoch === receipt.epoch && e.op === receipt.op : e.epoch === send.epoch && e.source === send.source)));
        return { group, send, receipt, reply, response, transport, linked,
            decision: linked ? only('decision') : undefined, reject: linked ? only('reject') : undefined };
    });
}
