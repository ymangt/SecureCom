import { createHash, randomBytes } from 'node:crypto';
import { closeSync, constants, existsSync, fsyncSync, lstatSync, mkdirSync, openSync, readFileSync,
    realpathSync, renameSync, writeFileSync } from 'node:fs';
import { join, resolve, dirname } from 'node:path';
import http from 'node:http';

export const id = () => randomBytes(16).toString('hex');
export const hex = s => typeof s === 'string' && /^[a-f0-9]{32}$/.test(s);
export const digest = bytes => createHash('sha256').update(bytes).digest('hex');
export function requireOK(ok, code = 'invalid') {
    if (!ok) throw Object.assign(Error(code), { safe:code });
}
export function directory(path) {
    if (!existsSync(path)) mkdirSync(path, { recursive:true, mode:0o700 });
    const s = lstatSync(path);
    requireOK(s.isDirectory() && !s.isSymbolicLink() && !(s.mode & 0o077) && s.uid === process.getuid()
        && !realpathSync(path).includes('/Backend/private'), 'private-directory-required');
    return realpathSync(path);
}
export function regular(path, limit = 32_000_000) {
    const s = lstatSync(path);
    requireOK(s.isFile() && s.nlink === 1 && s.size <= limit && realpathSync(path) === resolve(path)
        && !path.includes('/Backend/private/'), 'unsafe-input');
    return readFileSync(path, {flag:constants.O_RDONLY | constants.O_NOFOLLOW});
}
export function atomic(path, data) {
    const tmp = path + '.' + id();
    writeFileSync(tmp, data, {flag:'wx',mode:0o600,flush:true});
    renameSync(tmp,path);
    const fd = openSync(dirname(path),'r');
    try { fsyncSync(fd); } finally { closeSync(fd); }
}
export async function body(req, limit) {
    const parts = [];
    let n = 0;
    for await (const part of req) {
        n += part.length;
        requireOK(n <= limit,'size');
        parts.push(part);
    }
    return Buffer.concat(parts);
}
export function localServer(socket, action) {
    const server = http.createServer({requestTimeout:5000}, async (req,res) => {
        res.setHeader('Content-Type','application/json');
        try {
            requireOK(req.method === 'POST' && req.url === '/');
            const result = await action(JSON.parse(await body(req, 65536)));
            res.end(JSON.stringify(result ?? {}));
        } catch (e) { res.end(JSON.stringify({error:e.safe ?? 'unavailable'})); }
    });
    server.listen(socket);
    return server;
}
export function local(socketPath, input, timeout = 30000) {
    return new Promise((resolve,reject) => {
        const req = http.request({socketPath,method:'POST',agent:false}, async res => {
            try { resolve(JSON.parse(await body(res,4_000_000))); } catch (e) { reject(e); }
        });
        req.on('error',reject).setTimeout(timeout,()=>req.destroy(Error('timeout')));
        req.end(JSON.stringify(input));
    });
}
export const childPath = (root,run) => {
    requireOK(hex(run));
    return directory(join(root,run));
};
