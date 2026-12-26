// Build-time checks only. Nothing in this file is linked into the iOS app.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { existsSync, readFileSync, readdirSync, renameSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { validOrigin } from '../Backend/phone-policy.mjs';
import { backendBuild } from '../Backend/diagnostics.mjs';

process.chdir(join(import.meta.dirname,'..'));
const run = (command,...args) => execFileSync(command,args,{encoding:'utf8'}).trim();
const json = file => JSON.parse(readFileSync(file,'utf8'));
const sha = file => createHash('sha256').update(readFileSync(file)).digest('hex');
const version = '0.4.0';
const variants = {standard:'40001',instrumented:'40002',developer:'40003',optimizedDeveloper:'40004'};
const lock = 'SecureCom.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved';
function save(path, data) {
    const temp = path+'.'+process.pid;
    writeFileSync(temp, JSON.stringify(data,null,2)+'\n',{mode:0o600,flag:'wx'});
    renameSync(temp,path);
}
function plist(path) {
    return JSON.parse(run('/usr/bin/plutil','-convert','json','-o','-',join(path,'Info.plist')));
}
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
function verifyApp(variant, app, platform='iphonesimulator') {
    assert(Object.hasOwn(variants,variant),'Unknown variant');
    run('/usr/bin/codesign','--verify','--deep','--strict',app);
    const info=plist(app);
    assert.equal(info.CFBundleIdentifier,'com.ymangt.SecureCom');
    assert.equal(info.CFBundleExecutable,'SecureCom');
    assert.equal(info.CFBundleShortVersionString,version);
    assert.equal(info.CFBundleVersion,variants[variant]);
    assert.equal(info.SecureComVariant,variant);
    assert.equal(info.DTPlatformName,platform);
    if (platform==='iphoneos') {
        assert.equal(info.NSAppTransportSecurity,undefined,'Unexpected phone transport override');
        assert(validOrigin(info.SecureComApprovalOrigin,'https') && new URL(info.SecureComApprovalOrigin).port > 1023,
            'Configure the phone approval HTTPS origin with an explicit private service port');
        assert(validOrigin(info.SecureComMediaOrigin,'wss'),'Configure the phone media WSS origin');
    } else {
        assert.deepEqual(info.NSAppTransportSecurity,{NSAllowsLocalNetworking:true});
        assert.equal(info.SecureComApprovalOrigin,undefined);
        assert.equal(info.SecureComMediaOrigin,undefined);
    }
    const debug=variant==='developer';
    const dylib=join(app,'SecureCom.debug.dylib');
    assert.equal(existsSync(dylib),debug,'Unexpected debug image layout');
    const binary=debug?dylib:join(app,'SecureCom');
    const data=readFileSync(binary);
    assert(existsSync(join(app,'Frameworks/LiveKitWebRTC.framework/LiveKitWebRTC')));
    // Include the debug launcher, auxiliary frameworks and packaged resources.
    // The standalone harness link requires these markers as a positive control.
    const fixture=['SCNativeGate','scSetAudioFixture:invoke:generation:','fixtureRejectObsoleteTrack',
        'takeReceipts','SC_LOOPBACK_RECEIPTS','sc_fixture_observe','ObservedGate',
        'scInstallProtection:perform:ticket:','scInstallProtection:perform:prepare:transform:ticket:',
        'scBindReceiver:ticket:trailer:','SCProtectedGate','EXPERIMENTAL-SecureCom-v3-SFrame-'];
    for (const file of files(app,true)) {
        const bytes=file===binary ? data : readFileSync(file);
        assert(!fixture.some(marker=>bytes.includes(marker)),'Unexpected media fixture in app package');
    }
    const developer=debug || variant==='optimizedDeveloper';
    const capture=variant!=='standard';
    // Positive controls use long strings retained even by optimized Swift.
    for (const marker of ['X-SC-Observation','SecureCom.diagnostic.path','DiagnosticTransfer']) {
        assert.equal(data.includes(marker),capture,variant+' capture marker '+marker);
    }
    assert.equal(data.includes('capture-stop-now'),developer,variant+' phone privacy controls');
    if (!capture) assert(!data.includes('TransferConsent'),'Unexpected log transfer consent');
    assert.equal(data.includes('Call activity will appear here.'),developer,variant+' developer controls');
    if (!developer) for (const marker of ['full-trace','FullCallTrace','Clear Trace']) {
        assert(!data.includes(marker),'Unexpected trace interface: '+marker);
    }
    if (!capture) for (const marker of ['--sc-managed','--sc-run','CaptureLibrary','_TtC9SecureCom11Diagnostics']) {
        assert(!data.includes(marker),'Unexpected capture workflow: '+marker);
    }
    return {variant,version,build:info.CFBundleVersion,platform,sdk:info.DTSDKName,xcode:info.DTXcodeBuild,
        image:sha(binary),executable:sha(join(app,'SecureCom')),developer,capture};
}
// Compare against reviewed pins, never regenerate expectations from the workspace.
function verifyProtectedInputs() {
    const protectedMedia=json('Vendor/ProtectedMedia.json');
    assert.equal(fingerprint([...files('SecureMedia',true),...protectedMedia.recipes].sort()),
        protectedMedia.inputSHA256,'Protected media sources or build recipes changed');
    return sha('Vendor/ProtectedMedia.json');
}
function verifyDependencies(checkBinaries=false,root='build/SimulatorBuild/SourcePackages') {
    const sdk='Vendor/client-sdk-swift';
    const {liveKitSwift,frameworks}=json('Vendor/dependencies.json');
    for (const [path,expected] of Object.entries(liveKitSwift.localSHA256))
        assert.equal(sha(join(sdk,path)),expected,'LiveKit local change: '+path);
    const snapshot=[join(sdk,'Package.swift'),...files(join(sdk,'Sources')),join(sdk,'LICENSE'),join(sdk,'NOTICE')];
    assert.equal(fingerprint(snapshot),liveKitSwift.snapshotSHA256,'LiveKit snapshot or notices changed');
    const pins=json(lock).pins;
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
function inputs() {
    const sdk='Vendor/client-sdk-swift';
    const pin=readFileSync('.node-version','utf8').trim();
    assert.equal(process.versions.node,pin);
    assert.equal(json('Backend/package.json').engines.node,pin);
    assert.equal(json('Backend/package-lock.json').packages[''].engines.node,pin);
    const inventory=verifyDependencies();
    const npm=Object.entries(json('Backend/package-lock.json').packages).filter(([path])=>path)
        .map(([path,{version,resolved,integrity}])=>({path,version,resolved,integrity}));
    return {inventory,protectedMedia:verifyProtectedInputs(),npm,node:pin,backend:backendBuild(),npmLock:sha('Backend/package-lock.json'),
        swiftLock:sha(lock),packages:json(lock).pins.map(({identity,state})=>({identity,...state})),
        liveKitServerSDK:json('Backend/package-lock.json').packages['node_modules/livekit-server-sdk'].version,
        liveKitSwift:{base:'2.20.1',source:fingerprint([join(sdk,'Package.swift'),...files(join(sdk,'Sources'))])},
        appSources:fingerprint([...files('SecureCom'),'SecureCom-Info.plist','SecureCom-Simulator-Info.plist','SecureCom.xcodeproj/project.xcproj'])};
}
function provenance() {
    return {revision:run('git','rev-parse','HEAD'),dirty:!!run('git','status','--porcelain'),
        xcode:run('/usr/bin/xcodebuild','-version'),swift:run('/usr/bin/xcrun','swiftc','--version')};
}
function dependencies(root) {
    const lock=json('Backend/package-lock.json');
    const installed={};
    for (const [path,pkg] of Object.entries(lock.packages)) {
        if (!path || pkg.dev) continue;
        const module=json(join(root,path,'package.json'));
        assert.equal(module.version,pkg.version,'Incorrect dependency '+path);
        installed[path]=module.version;
    }
    return installed;
}

function mac(app) {
    const contents=join(app,'Contents'), resources=join(contents,'Resources');
    const info=plist(contents);
    assert.equal(info.CFBundleIdentifier,'com.ymangt.SecureComDiagnostics');
    assert.equal(info.CFBundleShortVersionString,version);
    assert.equal(backendBuild(join(resources,'Backend')),backendBuild(),'Stale packaged backend');
    for (const dir of ['Backend','DiagnosticsCollector','scripts']) {
        for (const file of readdirSync(join(resources,dir))) {
            if (file.endsWith('.mjs') || file.endsWith('.json')) {
                assert.equal(sha(join(resources,dir,file)),sha(join(dir,file)),'Stale packaged '+file);
            }
        }
    }
    for (const path of ['collector','controller','launch','performance','private','publish','review']) {
        assert(existsSync(join(resources,'DiagnosticsCollector',path+'.mjs')),'Missing packaged '+path);
    }
    assert(!existsSync(join(resources,'Backend/private')),'Private backend data cannot be packaged');
    assert.equal(readFileSync(join(resources,'node-path.txt'),'utf8'),process.execPath);
    assert.equal(readFileSync(join(resources,'project-backend.txt'),'utf8'),join(process.cwd(),'Backend'));
    const packages=dependencies(join(resources,'Backend'));
    assert.deepEqual(packages,dependencies('Backend'));
    const bin=join(contents,'MacOS','SecureComDiagnostics');
    return {version,build:info.CFBundleVersion,executable:sha(bin),packages,
        sources:fingerprint(['DiagnosticsMac/Package.swift',...files('DiagnosticsMac/Sources')]),
        controller:sha(join(resources,'DiagnosticsCollector/controller.mjs')),backend:backendBuild()};
}

// Check the exact commit candidate, without staging files or enumerating enrollment data.
function checkSources() {
    const tracked=new Set(run('git','ls-files','-z').split('\0'));
    const required=new Set(['.node-version','SecureCom-Info.plist','SecureCom-Simulator-Info.plist','SecureCom.xcodeproj/project.xcproj',lock,
        'Backend/package.json','Backend/package-lock.json','DiagnosticsMac/Package.swift','docs/reviewer.md',
        'Vendor/README.md','Vendor/dependencies.json','docs/diagnostics.md','docs/diagnostics-hardware.md',
        'docs/testing.md','SecureCom.xcodeproj/xcshareddata/xcschemes/SecureComChecks.xcscheme',
        'Vendor/client-sdk-swift/Package.swift','Vendor/client-sdk-swift/LICENSE',
        'Vendor/client-sdk-swift/NOTICE','scripts/release-check.mjs','scripts/install-node.sh','scripts/node.sh',
        'scripts/build-simulator-variant.sh','scripts/build-diagnostics-mac.sh','scripts/check-build-policy.sh',
        'scripts/release-regression.py','scripts/release-results.mjs','scripts/performance.mjs',
        'scripts/release-acceptance.mjs','scripts/release-acceptance.test.mjs','scripts/test_release_regression.py',
        'scripts/test-fast.sh','scripts/campaign-evidence.mjs','scripts/campaign-limits.mjs',
        'scripts/assertions-v3.mjs','scripts/synthetic-audio.mjs','scripts/synthetic-audio.test.mjs',
        'docs/call-test-strategy.md','docs/expanded-campaign.md','docs/e2ee-acceptance.md',
        'SecureCom.xcodeproj/xcshareddata/xcschemes/PeerTLSInteropTests.xcscheme',
        'SecureCom.xcodeproj/xcshareddata/xcschemes/FrameInteropTests.xcscheme',
        'PeerTLSInteropTests/PublicEncodingTests.swift','FrameInteropTests/SyntheticPCMTests.swift',
        'FrameInteropTests/MediaGate.swift','FrameInteropTests/MediaGateTests.swift',
        'ProtectedMediaHarness/FrameBridge.h','ProtectedMediaHarness/FrameBridge.cpp',
        'ProtectedMediaHarness/ProtectedMediaHarness.swift','ProtectedMediaHarness/NativePeer.m',
        'ProtectedMediaHarness/RoomPeer.swift','ProtectedMediaHarness/Observer/main.go',
        'ProtectedMediaHarness/Observer/go.mod','ProtectedMediaHarness/Observer/go.sum','ProtectedMediaHarness/Observer/sframe.go',
        'ProtectedMediaHarness/Forwarding/main.go','ProtectedMediaHarness/Forwarding/go.mod',
        'ProtectedMediaHarness/Forwarding/go.sum','scripts/build-frame-peer.sh',
        'scripts/build-frame-fixture.sh','scripts/test-frame-fixture.sh','scripts/test-native-frame.sh',
        'scripts/test-frame-room.sh','scripts/test-frame-room.mjs','docs/frame-comparison.md',
        'ProtectedMediaHarness/Mandatory/SFrameGate.hpp','ProtectedMediaHarness/Mandatory/GateTests.cpp',
        'ProtectedMediaHarness/Mandatory/QueueScope.hpp','ProtectedMediaHarness/Mandatory/verify_rebuild.py',
        'ProtectedMediaHarness/Mandatory/NativeGate.h','ProtectedMediaHarness/Mandatory/NativeGate.mm',
        'ProtectedMediaHarness/Mandatory/Room.swift','ProtectedMediaHarness/Mandatory/verify-room.mjs',
        'ProtectedMediaHarness/Mandatory/markers.mjs','ProtectedMediaHarness/Mandatory/markers.test.mjs',
        'ProtectedMediaHarness/Mandatory/receipts.mjs','ProtectedMediaHarness/Mandatory/receipts.test.mjs',
        'ProtectedMediaHarness/Mandatory/relay.py','scripts/build-frame-receipts.sh','scripts/test-frame-receipts.sh',
        'ProtectedMediaHarness/Mandatory/prepare_sdk.py','ProtectedMediaHarness/Mandatory/boundaries.py',
        'scripts/build-sframe-native.sh','scripts/build-sframe-sdk.sh','scripts/build-sframe-webrtc.sh',
        'scripts/link-sframe-room.sh','scripts/test-sframe-gate.sh','scripts/test-sframe-room.sh',
        'docs/sframe-prototype.md',
        'PeerTLSInteropTests/PeerTLS.c','PeerTLSInteropTests/PeerTLS.h',
        'PeerTLSInteropTests/PeerHarness.swift','PeerTLSInteropTests/PeerHandshakeTests.swift',
        'SecureMedia/Approval/ApprovalV3.swift','PeerTLSInteropTests/ApprovalV3Tests.swift',
        'scripts/build-peer-tls.sh','scripts/test-peer-tls.sh','scripts/peer-tls-smoke.c',
        'scripts/peer-tls-endpoint.swift','scripts/peer-tls-interop.mjs',
        'scripts/peer-tls-relay.mjs','scripts/peer-tls-relay.test.mjs',
        'SecureMedia/Approval/ApprovalRecord.swift','SecureMedia/TLS/PeerWire.h',
        'SecureMedia/TLS/PeerTLS.c','SecureMedia/TLS/PeerTLS.h','SecureMedia/Native/Gate.hpp',
        'SecureMedia/Native/Media.mm','SecureMedia/Native/Media.h','SecureMedia/Native/Install.h',
        'SecureMedia/Native/module.modulemap','SecureMedia/Native/cisco.patch',
        'SecureMedia/Session/Authorization.swift','SecureMedia/Session/CallConsent.swift',
        'SecureMedia/Session/Deployment.swift','SecureMedia/Session/ReceiverProgress.swift',
        'Vendor/ProtectedMedia.json','docs/protected-audio.md','ProtectedMediaHarness/Integrated/relay.py',
        'SecureMedia/Session/CallSecuritySession.swift','SecureMedia/Session/AudioEngineLease.swift',
        'SecureMedia/Session/MediaControl.swift','SecureMedia/Session/ProtectedAudioCall.swift',
        'SecureMedia/RTC/Fence.hpp','SecureMedia/RTC/device.gn','SecureMedia/RTC/simulator.gn',
        'SecureMedia/RTC/livekit.patch','SecureMedia/RTC/webrtc.patch',
        'scripts/peer-approval-fixture.swift','scripts/peer-tls-profile.mjs',
        'scripts/build-protected-rtc.sh','scripts/build-protected-crypto.sh','scripts/build-protected-sdk.sh',
        'scripts/build-protected-native.sh','scripts/build-protected-call.sh','scripts/build-protected-probes.sh',
        'ProtectedMediaHarness/Integrated/SDKProbes.swift','scripts/verify-protected-abi.py',
        'ProtectedMediaHarness/Integrated/PacketTests.cpp','ProtectedMediaHarness/Integrated/PacketRTC.cc',
        'ProtectedMediaHarness/Integrated/GateFixture.hpp','scripts/test-protected-packets.sh',
        'scripts/test-protected-classifier.mjs','scripts/report-protected-matrix.py','scripts/test-protected-report.py',
        'scripts/archive-protected-call.py','scripts/test-protected-release.py','scripts/test-protected-repeats.py',
        'scripts/test-protected-consent.sh','ProtectedMediaHarness/ConsentTests.swift',
        'scripts/test-protected-vectors.sh','ProtectedMediaHarness/ProtectedVectors.cpp',
        'ProtectedMediaHarness/ProtectedShutdown.cpp',
        'scripts/test-protected-controls.sh','scripts/test-protected-gate.sh','scripts/test-protected-matrix.sh',
        'ProtectedMediaHarness/Integrated/Client.swift','ProtectedMediaHarness/Integrated/rooms.mjs',
        'ProtectedMediaHarness/Integrated/Controls.swift','ProtectedMediaHarness/Integrated/controls.mjs',
        'ProtectedMediaHarness/Integrated/GateTests.cpp','ProtectedMediaHarness/Integrated/TLSTests.c',
        'ProtectedMediaHarness/Integrated/Observed.mm','ProtectedMediaHarness/Integrated/Independent.swift',
        'ProtectedMediaHarness/Integrated/Consumer.swift','ProtectedMediaHarness/Integrated/ledger.mjs',
        'ProtectedMediaHarness/Integrated/ledger.test.mjs','scripts/build-observed-client.sh',
        'scripts/verify-protected-release.py','scripts/package-protected-call.sh',
        'scripts/sync-protected-rtc.sh','scripts/verify-protected-source.py',
        'PeerTLSInteropTests/PeerBoundaryTests.swift','scripts/build-peer-reference.sh',
        'scripts/test-peer-reference.sh','scripts/peer-tls-reference.c','scripts/peer-tls-native.c',
        'scripts/peer-tls-json.mjs','scripts/peer-tls-service.mjs','scripts/peer-tls-service.test.mjs',
        'SecureCom.xcodeproj/xcshareddata/xcschemes/SecureCom.xcscheme',
        'Backend/start.mjs','Backend/server.mjs','Backend/diagnostics.mjs','DiagnosticsCollector/controller.mjs',
        'Vendor/client-sdk-swift/Sources/LiveKit/Support/Logger.swift',
        'SecureCom/BuildPolicy.swift','SecureCom/CallPresentation.swift','SecureCom/CallStatusGroup.swift',
        'SecureCom/CallStyle.swift','SecureCom/ReleaseCallView.swift','DiagnosticsCollector/performance.mjs',
        'Vendor/client-sdk-swift/Sources/LiveKit/Track/Remote/RemoteAudioTrack+Progress.swift']);
    for (const root of ['SecureCom','SecureComTests','SecureComSmokeTests','PeerTLSInteropTests','FrameInteropTests','ProtectedMediaHarness','SecureMedia','DiagnosticsMac/Sources',
        'DiagnosticsMac/Tests','SecureCom.xcodeproj/xcshareddata/xcschemes','Vendor/client-sdk-swift/Sources']) {
        if (!existsSync(root)) { required.add(root); continue; }
        for (const path of files(root)) required.add(path);
    }
    for (const dir of ['Backend','DiagnosticsCollector','scripts']) {
        if (!existsSync(dir)) { required.add(dir); continue; }
        for (const name of readdirSync(dir)) if (/\.(mjs|sh|py|swift)$/.test(name)) required.add(join(dir,name));
    }
    const missing=[...required].filter(path=>!existsSync(path));
    const untracked=[...required].filter(path=>!tracked.has(path));
    // Only the six checked-in synthetic example names are expected here.
    const examples=new Set(['A','B','N'].flatMap((role,i)=>[
        'docs/diagnostic-example/'+role+'.ndjson',
        'docs/diagnostic-report-example/'+role+'-'+'abc'[i].repeat(32)+'.ndjson'
    ]));
    const unsafe=[...tracked].filter(path=>!examples.has(path) && /(^|\/)(private|node_modules|build|\.build|[^/]+\.xcresult)(\/|$)|\.(pem|p12|key|ndjson|ipa|mobileprovision)$|(^|\/)\.env(?!\.example$)/i.test(path));
    const dirty=run('git','status','--porcelain','--untracked-files=no')!=='';
    const report={missing,untracked,unsafeTrackedCount:unsafe.length,dirty};
    console.log(JSON.stringify(report,null,2));
    if (missing.length || untracked.length || unsafe.length || dirty) process.exitCode=1;
}

const [command,variant,app,out]=process.argv.slice(2);
switch (command) {
case 'sources':
    verifyProtectedInputs();
    checkSources();
    break;
case 'app':
    save(out,{...provenance(),inputs:inputs(),app:verifyApp(variant,app)});
    break;
case 'archive':
    verifyApp('standard',join(variant,'Products/Applications/SecureCom.app'),'iphoneos');
    break;
case 'mac':
    run('/usr/bin/codesign','--verify','--deep','--strict',variant);
    save(app,{...provenance(),inputs:inputs(),mac:mac(variant)});
    break;
case 'dependencies':
    verifyDependencies(true,variant);
    console.log('Verified LiveKit source, local patches, binary manifests and four iOS slices.');
    break;
case 'verify': {
    verifyDependencies(true);
    const expected=inputs();
    const builds=[];
    for (const name of Object.keys(variants)) {
        const folder=name[0].toUpperCase()+name.slice(1);
        const dir=join('build/SimulatorBuild',folder);
        const record=json(join(dir,'manifest.json'));
        const config=name==='developer'?'Debug':'Release';
        const verified=verifyApp(name,join(dir,'Build/Products',config+'-iphonesimulator','SecureCom.app'));
        assert.deepEqual(record.app,verified);
        assert.equal(record.revision,run('git','rev-parse','HEAD'),'Rebuild '+name+' from this revision');
        assert.deepEqual(record.inputs,expected,'Rebuild '+name+' from the current inputs');
        builds.push(verified);
    }
    const current='build/Current/SecureCom Diagnostics.app';
    run('/usr/bin/codesign','--verify','--deep','--strict',current);
    const diagnostics=mac(current);
    const record=json('build/Current/manifest.json');
    assert.deepEqual(record.inputs,expected,'Rebuild Mac Diagnostics');
    assert.deepEqual(record.mac,diagnostics);
    assert.equal(record.revision,run('git','rev-parse','HEAD'),'Rebuild Diagnostics from this revision');
    const media=process.env.SECURECOM_LIVEKIT_BIN || 'Backend/private/bin/livekit-server';
    const server=existsSync(media)?{sha256:sha(media),version:run(media,'--version').split('\n')[0]}:null;
    save('build/release-manifest.json',{...provenance(),inputs:expected,builds,diagnostics,localMediaServer:server});
    console.log('Verified four variants and Diagnostics. See build/release-manifest.json');
    break;
}
default: throw Error('Expected app, archive, mac, dependencies, verify or sources');
}
