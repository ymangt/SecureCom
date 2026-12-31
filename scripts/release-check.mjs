// Build-time checks only. Nothing in this file is linked into the iOS app.
import assert from 'node:assert/strict';
import { run, json, sha, protectedLock, files, fingerprint, verifyDependencies } from './sdk-dependencies.mjs';
import { existsSync, readFileSync, readdirSync, renameSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { validOrigin } from '../Backend/phone-policy.mjs';
import { backendBuild } from '../Backend/diagnostics.mjs';
import { checkRuntime, runtimeInputs } from './diagnostic-inventory.mjs';

process.chdir(join(import.meta.dirname,'..'));
const version = '0.4.0';
const variants = {standard:'40001',instrumented:'40002',developer:'40003'};
function save(path, data) {
    const temp = path+'.'+process.pid;
    writeFileSync(temp, JSON.stringify(data,null,2)+'\n',{mode:0o600,flag:'wx'});
    renameSync(temp,path);
}
function plist(path) {
    return JSON.parse(run('/usr/bin/plutil','-convert','json','-o','-',join(path,'Info.plist')));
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
    // Verify the signed product first. Compare only temporary copies when
    // normalizing Xcode's signatures against the reviewed framework slices.
    run('/usr/bin/python3','-B','scripts/protected-app.py','embedded',app,platform);
    const capture=variant!=='standard';
    // Positive controls use long strings retained even by optimized Swift.
    for (const marker of ['X-SC-Observation','SecureCom.diagnostic.path','DiagnosticTransfer']) {
        assert.equal(data.includes(marker),capture,variant+' capture marker '+marker);
    }
    assert.equal(data.includes('capture-stop-now'),debug,variant+' phone privacy controls');
    if (!capture) assert(!data.includes('TransferConsent'),'Unexpected log transfer consent');
    assert.equal(data.includes('Call activity will appear here.'),debug,variant+' developer controls');
    if (!debug) for (const marker of ['full-trace','FullCallTrace','Clear Trace']) {
        assert(!data.includes(marker),'Unexpected trace interface: '+marker);
    }
    if (!capture) for (const marker of ['--sc-managed','--sc-run','CaptureLibrary','_TtC9SecureCom11Diagnostics']) {
        assert(!data.includes(marker),'Unexpected capture workflow: '+marker);
    }
    return {variant,version,build:info.CFBundleVersion,platform,sdk:info.DTSDKName,xcode:info.DTXcodeBuild,
        image:sha(binary),executable:sha(join(app,'SecureCom')),developer:debug,capture};
}
// Compare against reviewed pins, never regenerate expectations from the workspace.
function verifyProtectedInputs() {
    const protectedMedia=json('Vendor/ProtectedMedia.json');
    assert.equal(fingerprint([...files('SecureMedia',true),...protectedMedia.recipes].sort()),
        protectedMedia.inputSHA256,'Protected media sources or build recipes changed');
    return sha('Vendor/ProtectedMedia.json');
}
function inputs() {
    const sdk='Vendor/client-sdk-swift';
    const pin=readFileSync('.node-version','utf8').trim();
    assert.equal(process.versions.node,pin);
    assert.equal(json('Backend/package.json').engines.node,pin);
    assert.equal(json('Backend/package-lock.json').packages[''].engines.node,pin);
    const inventory=verifyDependencies(false,undefined,protectedLock);
    const npm=Object.entries(json('Backend/package-lock.json').packages).filter(([path])=>path)
        .map(([path,{version,resolved,integrity}])=>({path,version,resolved,integrity}));
    return {inventory,protectedMedia:verifyProtectedInputs(),npm,node:pin,backend:backendBuild(),npmLock:sha('Backend/package-lock.json'),
        swiftLock:sha(protectedLock),packages:json(protectedLock).pins.map(({identity,state})=>({identity,...state})),
        liveKitServerSDK:json('Backend/package-lock.json').packages['node_modules/livekit-server-sdk'].version,
        liveKitSwift:{base:'2.20.1',source:fingerprint([join(sdk,'Package.swift'),...files(join(sdk,'Sources'))])},
        appSources:fingerprint([...files('SecureCom'),'SecureCom-Info.plist','SecureCom-Simulator-Info.plist','SecureCom.xcodeproj/project.xcproj',
            'Vendor/ProtectedApp/Package.swift','Vendor/ProtectedApp/archive.sha256'])};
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
    const runtime=checkRuntime(resources,process.cwd());
    const packages=dependencies(join(resources,'Backend'));
    assert.deepEqual(packages,dependencies('Backend'));
    const bin=join(contents,'MacOS','SecureComDiagnostics');
    return {version,build:info.CFBundleVersion,executable:sha(bin),packages,
        sources:fingerprint(['DiagnosticsMac/Package.swift',...files('DiagnosticsMac/Sources')]),
        ...runtime};
}

// Check the exact commit candidate, without staging files or enumerating enrollment data.
function checkSources() {
    const tracked=new Set(run('git','ls-files','-z').split('\0'));
    const required=new Set(['.node-version','SecureCom-Info.plist','SecureCom-Simulator-Info.plist','SecureCom.xcodeproj/project.xcproj',protectedLock,
        'Vendor/ProtectedApp/Package.swift','Vendor/ProtectedApp/archive.sha256','scripts/protected-app.py',
        'scripts/test-protected-app.py','SecureCom/CallAttemptDriver.swift','SecureComTests/CallAttemptDriverTests.swift',
        'SecureCom/CallHandshake.swift','SecureCom/OrderedRelay.swift','SecureComTests/AttemptFixture.swift',
        'SecureCom/InitialAudio.swift','SecureComTests/InitialAudioFixture.swift','SecureComTests/InitialAudioTests.swift',
        'SecureComTests/SimulatorMicrophoneTests.swift','scripts/test-initial-audio.sh','scripts/test-initial-audio.mjs',
        'scripts/verify-initial-audio.mjs','scripts/initial-audio.test.mjs',
        'SecureCom/AudioMonitoring.swift','SecureComTests/AudioMonitoringTests.swift',
        'SecureComTests/SimulatorMonitoring.swift','scripts/monitor-audio.mjs','scripts/monitor-audio.test.mjs',
        'scripts/test-protected-stops.py','scripts/audio_build_cache.py','scripts/test_audio_build_cache.py',
        'SecureComTests/CallLifecycleTests.swift','scripts/test-call-attempt.sh','scripts/test-call-attempt.mjs',
        'scripts/verify-call-attempt.mjs','scripts/diagnostic-attempt.test.mjs',
        'scripts/stock-0.4-tests.patch','scripts/test-stock-history.sh',
        'Backend/package.json','Backend/package-lock.json','DiagnosticsMac/Package.swift','docs/reviewer.md',
        'Vendor/README.md','Vendor/dependencies.json','docs/diagnostics.md','docs/diagnostics-hardware.md',
        ...json('Vendor/ProtectedMedia.json').recipes,
        'docs/testing.md','SecureCom.xcodeproj/xcshareddata/xcschemes/SecureComChecks.xcscheme',
        'Vendor/client-sdk-swift/Package.swift','Vendor/client-sdk-swift/LICENSE',
        'Vendor/client-sdk-swift/NOTICE','scripts/release-check.mjs','scripts/install-node.sh','scripts/node.sh',
        'scripts/build-simulator-variant.sh','scripts/build-diagnostics-mac.sh','scripts/check-build-policy.sh',
        'scripts/release-regression.py','scripts/release-results.mjs','scripts/performance.mjs',
        'scripts/release-acceptance.mjs','scripts/release-acceptance.test.mjs','scripts/test_release_regression.py',
        '.github/workflows/fast.yml','scripts/test-fast.sh','scripts/run-fast.mjs','scripts/run-fast.py',
        '.github/workflows/apple.yml','scripts/test-public-apple.sh','scripts/test-local-apple.sh',
        'scripts/apple_checks.py','scripts/test_apple_checks.py',
        'scripts/campaign-evidence.mjs','scripts/campaign-limits.mjs',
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
        'ProtectedMediaHarness/Integrated/SDKProbes.swift','ProtectedMediaHarness/Integrated/Startup.mm',
        'ProtectedMediaHarness/Integrated/RestartScheduling.hpp','ProtectedMediaHarness/Integrated/RestartSchedulingTests.cpp',
        'scripts/verify-protected-abi.py',
        'ProtectedMediaHarness/Integrated/PacketTests.cpp','ProtectedMediaHarness/Integrated/PacketRTC.cc',
        'ProtectedMediaHarness/Integrated/GateFixture.hpp','scripts/test-protected-packets.sh',
        'scripts/test-protected-classifier.mjs','scripts/report-protected-matrix.py','scripts/test-protected-report.py',
        'scripts/archive-protected-call.py','scripts/test-protected-release.py','scripts/test-protected-repeats.py',
        'scripts/test-protected-startup.py','scripts/test-protected-offer.py','scripts/test-protected-startup-evidence.py',
        'scripts/test-protected-restart.py','scripts/test_protected_rules.py',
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
        ...runtimeInputs,'scripts/sdk-dependencies.mjs','scripts/diagnostic-inventory.mjs','Backend/service-v3.test.mjs','DiagnosticsCollector/runtime.test.mjs',
        'DiagnosticsCollector/staged.test.mjs',
        'scripts/service-approval-fixture.mjs','scripts/diagnostic-lab.mjs','docs/approval-service.md',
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
    const unsafe=[...tracked].filter(path=>path.startsWith('Vendor/ProtectedApp/Distribution/') ||
        !examples.has(path) && /(^|\/)(private|node_modules|build|\.build|[^/]+\.xcresult)(\/|$)|\.(pem|p12|key|ndjson|ipa|mobileprovision)$|(^|\/)\.env(?!\.example$)/i.test(path));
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
case 'protected-dependencies':
    assert(variant,'Pass the SourcePackages directory of the independent SDK build');
    verifyDependencies(true,variant,protectedLock);
    console.log('Verified LiveKit source, local patches, binary manifests and four iOS slices.');
    break;
case 'verify':
case 'verify-stage': {
    // Keep all checks identical when staging without replacing Current.
    const build = command==='verify-stage' ? variant : 'build';
    assert(build,'Expected a staging directory');
    run('/usr/bin/python3','-B','scripts/protected-app.py','check');
    const expected=inputs();
    const builds=[];
    for (const name of Object.keys(variants)) {
        const folder=name[0].toUpperCase()+name.slice(1);
        const dir=join(build,'SimulatorBuild',folder);
        const record=json(join(dir,'manifest.json'));
        const config=name==='developer'?'Debug':'Release';
        const verified=verifyApp(name,join(dir,'Build/Products',config+'-iphonesimulator','SecureCom.app'));
        assert.deepEqual(record.app,verified);
        assert.equal(record.revision,run('git','rev-parse','HEAD'),'Rebuild '+name+' from this revision');
        assert.deepEqual(record.inputs,expected,'Rebuild '+name+' from the current inputs');
        builds.push(verified);
    }
    const current=join(build,'Current','SecureCom Diagnostics.app');
    run('/usr/bin/codesign','--verify','--deep','--strict',current);
    const diagnostics=mac(current);
    const record=json(join(build,'Current/manifest.json'));
    assert.deepEqual(record.inputs,expected,'Rebuild Mac Diagnostics');
    assert.deepEqual(record.mac,diagnostics);
    assert.equal(record.revision,run('git','rev-parse','HEAD'),'Rebuild Diagnostics from this revision');
    const media=process.env.SECURECOM_LIVEKIT_BIN || 'Backend/private/bin/livekit-server';
    const server=existsSync(media)?{sha256:sha(media),version:run(media,'--version').split('\n')[0]}:null;
    const manifest=join(build,'release-manifest.json');
    save(manifest,{...provenance(),inputs:expected,builds,diagnostics,localMediaServer:server});
    console.log('Verified '+builds.length+' variants and Diagnostics. See '+manifest);
    break;
}
default: throw Error('Expected app, archive, mac, dependencies, verify, verify-stage or sources');
}
