import { createHash, randomBytes } from 'node:crypto';
import { createWriteStream, readFileSync, realpathSync, statSync } from 'node:fs';
import { once } from 'node:events';
import { join } from 'node:path';
import { valid } from './evidence.mjs';

export const randomID = () => randomBytes(16).toString('hex');
export const alias = (run, value) => createHash('sha256').update(run + ':' + value).digest('hex').slice(0, 24);
const routes = new Set(['register','call','state','challenge','approve','token','hangup','calibrate']);

// One private, exclusive file per launch. No queue behind stream backpressure.
export function capture(directory, run, source = 'N', onFailure = () => {}) {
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
            const event = { v: 1, run, source, epoch, seq: ++seq, wall: Date.now(),
                ms: +(performance.now() - start).toFixed(3), kind, ...fields };
            for (const k of Object.keys(event)) if (event[k] === undefined) delete event[k];
            if (kind !== 'end' && (seq > 30000 || stream.writableNeedDrain)) { drops++; return; }
            if (!valid(event)) { drops++; failure(); return; }
            stream.write(JSON.stringify(event) + '\n');
        } catch { failure(); }
    }
    function request(req, res) {
        // Exclude the entire exchange, including rejected and retried setup.
        if (req.url === '/register') return;
        const path = req.url.slice(1);
        const route = routes.has(path) ? path : 'other';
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
    const build = backendBuild();
    emit('begin', { build, os: process.versions.node, mode: source === 'N' ? 'node' : 'fixture' });
    return { file, run, epoch, build, request, emit, close, health:()=>({seq,drops}), call: id => id && alias(run, id) };
}
export function backendBuild(directory = import.meta.dirname) {
    const hash = createHash('sha256');
    for (const path of ['server.mjs','media.mjs','start.mjs','diagnostics.mjs','evidence.mjs','managed.mjs','phone-policy.mjs','package-lock.json']) {
        hash.update(readFileSync(join(directory, path)));
    }
    return hash.digest('hex');
}
