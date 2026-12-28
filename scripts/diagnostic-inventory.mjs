// Release-side allowlist, intentionally independent of both the copy script
// and the running processes' own module lists. Missing files must fail too.
import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {lstatSync, readFileSync, readdirSync, realpathSync} from 'node:fs';
import {join} from 'node:path';
import {backendBuild} from '../Backend/diagnostics.mjs';
import {helperBuild} from '../DiagnosticsCollector/launch.mjs';
import {observer} from '../DiagnosticsCollector/performance.mjs';

const expected={
    Backend:['start.mjs','server.mjs','media.mjs','managed.mjs','phone-policy.mjs','diagnostics.mjs','evidence.mjs',
        'approval-v3.mjs','call-relay.mjs','package.json','package-lock.json'],
    DiagnosticsCollector:['controller.mjs','collector.mjs','launch.mjs','performance.mjs','private.mjs','publish.mjs','review.mjs'],
    scripts:['diagnostics.mjs','performance.mjs','report.mjs'],
    docs:['reviewer.md'],
};
export const runtimeInputs=Object.freeze(Object.entries(expected).flatMap(([dir,names])=>names.map(x=>join(dir,x))));
const config=['observer.json','node-path.txt','project-backend.txt'];

function sha(root,input) {
    const file=join(root,input);
    const stat=lstatSync(file);
    assert(stat.isFile() && stat.nlink===1 && file===realpathSync(file),'Invalid runtime file '+input);
    return createHash('sha256').update(readFileSync(file)).digest('hex');
}

export function checkRuntime(resources,project) {
    const root=realpathSync(resources),source=realpathSync(project);
    for (const [dir,names] of Object.entries(expected)) {
        const folder=join(root,dir);
        assert(lstatSync(folder).isDirectory(),'Invalid package directory '+dir);
        const actual=readdirSync(folder);
        if (dir==='Backend' && actual.includes('node_modules')) {
            // The dependency tree is verified separately against the lock.
            assert(lstatSync(join(folder,'node_modules')).isDirectory());
            actual.splice(actual.indexOf('node_modules'),1);
        }
        assert.deepEqual(actual.sort(),[...names].sort(),'Unexpected or missing '+dir+' runtime file');
    }
    const files={};
    for (const file of runtimeInputs) {
        files[file]=sha(root,file);
        assert.equal(files[file],sha(source,file),'Stale packaged '+file);
    }
    for (const file of config) files[file]=sha(root,file);
    assert.equal(readFileSync(join(root,'node-path.txt'),'utf8'),process.execPath);
    assert.equal(readFileSync(join(root,'project-backend.txt'),'utf8'),join(source,'Backend'));
    const policy=observer(root);
    const backend=backendBuild(join(root,'Backend'));
    assert.equal(backend,backendBuild(join(source,'Backend')),'Stale packaged backend');
    return {backend,controller:helperBuild(root),observer:policy?.sha ?? 'disabled',files};
}
