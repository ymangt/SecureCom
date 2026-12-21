// Disposable paired tests only. Keep independent truth in the private lab, outside the reviewer inputs.
import { mkdtempSync, copyFileSync, symlinkSync, writeFileSync, readFileSync, realpathSync, existsSync } from 'node:fs';
import { join } from 'node:path';
import { randomInt } from 'node:crypto';
import { fileURLToPath } from 'node:url';
import { backendBuild } from '../Backend/diagnostics.mjs';
import { requireOK, directory, atomic } from '../DiagnosticsCollector/private.mjs';
const root=directory(process.env.SC_LIBRARY);
requireOK(root.startsWith('/private/tmp/') && !existsSync(join(root,'approval.sock')));
const source=fileURLToPath(new URL('../Backend/',import.meta.url));
const lab=mkdtempSync(join(root,'fixture-'));
const backend=directory(join(lab,'Backend'));
for (const file of ['start.mjs','server.mjs','media.mjs','managed.mjs','phone-policy.mjs','diagnostics.mjs','evidence.mjs','package.json','package-lock.json'])
    copyFileSync(join(source,file),join(backend,file));
symlinkSync(join(source,'node_modules'),join(backend,'node_modules'));
symlinkSync(fileURLToPath(new URL('../DiagnosticsCollector/',import.meta.url)),join(lab,'DiagnosticsCollector'));
const plan=process.argv.slice(2);
requireOK(plan.length && plan.every(x=>['ordinary','slow','interrupted'].includes(x)));
const cases=plan.map(type=>({type,ms:type==='ordinary'?0:randomInt(180,450)}));
const file=join(backend,'server.mjs');
const before=readFileSync(file,'utf8');
const after=before.replace('    async function respond(req, res) {','    const plans='+JSON.stringify(cases)+';\n    async function respond(req, res) {')
    .replace("        event?.('reply', { status: res.statusCode });",[
        "        if (req.url==='/approve' && !result?.error && !result.roomAccess && plans.length) {",
        '            const plan=plans.shift(), start=performance.now();',
        '            await new Promise(done=>setTimeout(done,plan.ms));',
        "            writeFileSync("+JSON.stringify(join(lab,'truth.ndjson'))+",JSON.stringify({...plan,actual:performance.now()-start})+'\\n',{flag:'a',mode:0o600});",
        "            if (plan.type==='interrupted') return res.destroy();",
        '        }',
        "        event?.('reply', { status: res.statusCode });"
    ].join('\n'));
requireOK(after.includes('plans.shift') && after.includes('const plans='));
writeFileSync(file,after);
// Identify this disposable backend without recording the blind test cases.
atomic(join(root,'fixture-build.json'),JSON.stringify({baseline:backendBuild(source),build:backendBuild(backend)}));
Object.assign(process.env,{SC_CONTROL:root,SC_SERVICE_DIR:directory(join(root,'simulator')),SC_PORTS:'18787,17880,17882',
    SECURECOM_LIVEKIT_BIN:join(source,'private/bin/livekit-server')});
await import(join(backend,'start.mjs'));
