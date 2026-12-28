// Independent of the app, service, collector and their release metadata.
// Both the protected build and the app verifier use these exact checks.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { readFileSync, readdirSync } from 'node:fs';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';

const run = (command,...args) => execFileSync(command,args,{encoding:'utf8'}).trim();
const json = file => JSON.parse(readFileSync(file,'utf8'));
const sha = file => createHash('sha256').update(readFileSync(file)).digest('hex');
const lock = 'SecureCom.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved';
const protectedLock = 'Vendor/ProtectedSDK/ProtectedSDK.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved';
function files(dir,includeAll=false) {
    return readdirSync(dir,{withFileTypes:true}).flatMap(item=>{
        const path=join(dir,item.name);
        if (!includeAll && ['.DS_Store','.build','xcuserdata'].includes(item.name)) return [];
        assert(!item.isSymbolicLink(),'Unexpected link in build sources: '+path);
        return item.isDirectory()?files(path,includeAll):[path];
    }).sort();
}
function fingerprint(paths) {
    const hash=createHash('sha256');
    for (const path of paths) hash.update(path+'\0'+sha(path)+'\n');
    return hash.digest('hex');
}
function verifyDependencies(checkBinaries=false,root='build/SimulatorBuild/SourcePackages',lockfile=lock) {
    const sdk='Vendor/client-sdk-swift';
    const {liveKitSwift,frameworks}=json('Vendor/dependencies.json');
    for (const [path,expected] of Object.entries(liveKitSwift.localSHA256))
        assert.equal(sha(join(sdk,path)),expected,'LiveKit local change: '+path);
    const snapshot=[join(sdk,'Package.swift'),...files(join(sdk,'Sources')),join(sdk,'LICENSE'),join(sdk,'NOTICE')];
    assert.equal(fingerprint(snapshot),liveKitSwift.snapshotSHA256,'LiveKit snapshot or notices changed');
    const pins=json(lockfile).pins;
    assert.deepEqual(pins.map(p=>p.identity).sort(),Object.keys(frameworks).sort());
    for (const {identity,location,state} of pins) {
        const pin=frameworks[identity];
        assert.equal(location,pin.repository);
        assert.equal(state.revision,pin.revision);
        assert.equal(state.version,pin.version);
        if (!checkBinaries) continue;
        const checkout=join(root,'checkouts',identity);
        assert.equal(run('git','-C',checkout,'rev-parse','HEAD'),pin.revision);
        const manifest=join(checkout,'Package.swift');
        assert.equal(sha(manifest),pin.manifestSHA256,identity+' manifest changed');
        const swift=readFileSync(manifest,'utf8');
        assert(swift.includes(pin.archive) && swift.includes(pin.archiveSHA256),identity+' archive mismatch');
        const target=pin.target;
        for (const slice of ['ios-arm64','ios-arm64_x86_64-simulator']) {
            const binary=join(root,'artifacts',identity,target,target+'.xcframework',slice,target+'.framework',target);
            assert.equal(sha(binary),pin.binarySHA256[slice],target+' changed for '+slice);
        }
    }
    return {liveKitSwift,frameworks};
}

export { run, json, sha, lock, protectedLock, files, fingerprint, verifyDependencies };

if (process.argv[1] && pathToFileURL(process.argv[1]).href===import.meta.url) {
    assert.equal(process.argv.length,3,'Expected the protected build SourcePackages directory');
    process.chdir(join(import.meta.dirname,'..'));
    verifyDependencies(true,process.argv[2],protectedLock);
    console.log('Verified protected SDK sources, revisions, manifests and four pinned slices.');
}
