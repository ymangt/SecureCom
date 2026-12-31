import { createHash, randomBytes } from 'node:crypto';
import { createWriteStream, lstatSync, readFileSync, realpathSync, statSync } from 'node:fs';
import { once } from 'node:events';
import { join } from 'node:path';
import { recordedRoute, valid } from './evidence.mjs';

export const randomID = () => randomBytes(16).toString('hex');
export const alias = (run, value) => createHash('sha256').update(run + ':' + value).digest('hex').slice(0, 24);

// One private, exclusive file per launch. No queue behind stream backpressure.
export function capture(directory, run, source = 'N', onFailure = () => {}) {
    const build = requireBackendBuild();
    if (!/^[a-f0-9]{32}$/.test(run)) throw Error('Invalid run');
    directory = realpathSync(directory);
    if (!['A','B','N'].includes(source) || directory.includes('/Backend/private') ||
        (statSync(directory).mode & 0o077) !== 0) throw Error('Private diagnostics folder required');
    const epoch = randomID();
    const file = join(directory, source + '-' + epoch + '.ndjson');
    const stream = createWriteStream(file, { flags: 'wx', mode: 0o600, highWaterMark: 128 * 1024, flush:true });
    const start = performance.now();
    let seq = 0, drops = 0, done = false, failed = false;
    function failure() {
        if (failed) return;
        failed = true;
        try { onFailure(); } catch { /* Never propagate observer failures. */ }
    }
    stream.on('error', failure);
    function emit(kind, fields = {}) {
        if (done || failed) return;
        try {
            const event = { v: 2, run, source, epoch, seq: ++seq, wall: Date.now(),
                ms: +(performance.now() - start).toFixed(3), kind, ...fields };
            for (const k of Object.keys(event)) if (event[k] === undefined) delete event[k];
            if (kind !== 'end' && (seq > 30000 || stream.writableNeedDrain)) { drops++; return; }
            if (!valid(event)) { drops++; failure(); return; }
            stream.write(JSON.stringify(event) + '\n');
        } catch { failure(); }
    }
    function request(req, res) {
        // Exclude the entire exchange, including rejected and retried setup.
        if (req.url === '/register' || req.url === '/directory') return;
        const path = req.url.slice(1);
        const route = recordedRoute(path);
        const raw = req.headers['x-sc-observation'];
        const match = typeof raw === 'string' && /^([a-f0-9]{32})\.([AB])\.([a-f0-9]{32})$/.exec(raw);
        const link = !raw ? 'missing' : !match ? 'invalid' : match[1] !== run ? 'mismatch' : 'linked';
        const context = { op: seq + 1, route, link };
        if (link === 'linked') Object.assign(context, { label: match[2], req: alias(run, match[3]) });
        const event = (kind, fields) => emit(kind, { ...context, ...fields });
        event('receipt');
        res.once('finish', () => event('finish', { status: res.statusCode }));
        res.once('close', () => { if (!res.writableFinished) event('aborted'); });
        return event;
    }
    async function close(reason) {
        if (done) return;
        emit('end', { drops, reason });
        done = true;
        if (failed) { stream.destroy(); return false; }
        const closed = once(stream, 'close');
        stream.end();
        return closed.then(() => !failed, () => false);
    }
    emit('begin', { build, os: process.versions.node, mode: source === 'N' ? 'node' : 'fixture' });
    return { file, run, epoch, build, request, emit, close, health:()=>({seq,drops}), call: id => id && alias(run, id) };
}
// Keep package construction and the independent release verifier in sync.
// The backend also executes the Mac helper's private socket implementation.
export const backendFiles=Object.freeze([
    'start.mjs','server.mjs','media.mjs','managed.mjs','phone-policy.mjs',
    'approval-v3.mjs','call-relay.mjs','diagnostics.mjs','evidence.mjs','package.json','package-lock.json',
]);

export function moduleDigest(root,paths) {
    const base=realpathSync(root);
    const hash=createHash('sha256');
    for (const name of [...paths].sort()) {
        const path=join(base,name);
        if (!lstatSync(path).isFile() || realpathSync(path)!==path) throw Error('Missing runtime input');
        // Frame by relative path and fixed-length per-file hash. Absolute
        // installation paths are deliberately independent of code identity.
        hash.update(name).update('\0').update(createHash('sha256').update(readFileSync(path)).digest());
    }
    return hash.digest('hex');
}

export function backendBuild(directory = import.meta.dirname) {
    return moduleDigest(directory,[...backendFiles,'../DiagnosticsCollector/private.mjs']);
}

// Never report a newly edited disk tree as the running backend's identity.
// The Mac command client also loads this module for status, stop and
// recovery. A missing service resource must not strand an existing run.
function snapshotBuild() {
    try { return backendBuild(); }
    catch { return undefined; }
}
export const loadedBackendBuild = snapshotBuild();

export function requireBackendBuild() {
    if (!loadedBackendBuild) throw Error('Incomplete approval service');
    return loadedBackendBuild;
}
