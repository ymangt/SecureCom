import Foundation
import CryptoKit
import Darwin

// All material is disposable. Only summary counts and durations leave this process.
private func check(_ value: Bool, _ line: Int = #line) {
    guard value else {
        FileHandle.standardError.write(Data("Frame check failed at line \(line)\n".utf8))
        exit(1)
    }
}
private func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

private final class Codec {
    let instance = audio_create()!
    deinit { audio_free(instance) }
    func packets(_ samples: [Int16]) -> [[UInt8]] {
        check(samples.count == 48000)
        // Four zero probes. A full final padded packet covers the known codec lookahead.
        let input = Array(repeating: Int16(0), count: 3840) + samples + Array(repeating: 0, count: 960)
        var buffer = [UInt8](repeating: 0, count: 1275)
        return stride(from: 0, to: input.count, by: 960).map { offset in
            let count = input.withUnsafeBufferPointer {
                audio_encode(instance, $0.baseAddress! + offset, &buffer, 1275)
            }
            check(count == 160)
            return Array(buffer.prefix(Int(count)))
        }
    }
    func decode(_ frame: [UInt8]) -> [Int16] {
        var out = [Int16](repeating: 0, count: 960)
        check(audio_decode(instance, frame, Int32(frame.count), &out) == 960)
        return out
    }
}

private struct Calibration {
    let encoded: [[UInt8]]
    let decoded: [Int16]
    init(_ reference: [Int16]) {
        let source = Codec(), sink = Codec()
        encoded = source.packets(reference)
        decoded = encoded.flatMap(sink.decode)
        let delay = Int(audio_delay(source.instance))
        check(delay >= 0 && delay < 960 && encoded.count == 55)
        var minimum = 1.0, lowestGain = Double.infinity
        for block in 0..<50 {
            var dot = 0.0, x2 = 0.0, y2 = 0.0
            for i in (block*960)..<((block+1)*960) {
                let x = Double(reference[i]), y = Double(decoded[3840+delay+i])
                dot += x*y; x2 += x*x; y2 += y*y
            }
            check(x2 > 0 && y2 > 0)
            minimum = min(minimum, dot / sqrt(x2*y2))
            lowestGain = min(lowestGain, sqrt(y2/x2))
        }
        print("control frames=55 opusBytes=160 delay=\(delay) minCorrelation=\(minimum) minGain=\(lowestGain)")
        check(minimum >= 0.95 && lowestGain >= 0.1)
    }
}

private final class Pair {
    let instance: OpaquePointer
    init(_ format: MediaFormat, _ material: [UInt8], _ id: UInt64) {
        check(material.count == 32)
        instance = frame_create(format == .sframe ? 1 : 0, material, id)!
    }
    deinit { frame_free(instance) }
    func seal(_ packet: [UInt8], source: UInt32, timestamp: UInt32) -> [UInt8] {
        var dst = [UInt8](repeating: 0, count: 1308)
        let count = frame_seal(instance, packet, Int32(packet.count), source, timestamp, &dst, 1308)
        check(count > 0)
        return Array(dst.prefix(Int(count)))
    }
    func open(_ wire: [UInt8]) -> [UInt8]? {
        var dst = [UInt8](repeating: 0, count: 1308)
        let count = frame_open(instance, wire, Int32(wire.count), &dst, 1308)
        if count <= 0 {
            check(dst.allSatisfy { $0 == 0 })
            return nil
        }
        return Array(dst.prefix(Int(count)))
    }
}

// Independent receiver. Authenticates the observed bytes and extracts the
// sender marker from the payload. Never trusts an external packet ordinal.
private struct Verifier {
    let format: MediaFormat
    let key: SymmetricKey
    let salt: [UInt8]
    let kid: UInt64
    init(_ format: MediaFormat, _ bytes: [UInt8], _ kid: UInt64) {
        self.format = format
        self.kid = kid
        let input = SymmetricKey(data: bytes)
        if format == .liveKit {
            key = HKDF<SHA256>.deriveKey(inputKeyMaterial: input, salt: Array("LKFrameEncryptionKey".utf8),
                                         info: [UInt8](repeating: 0, count: 128), outputByteCount: 32)
            salt = []
        } else {
            func expand(_ label: String, _ length: Int) -> SymmetricKey {
                let suffix = withUnsafeBytes(of: kid.bigEndian) { Array($0) } + [0,5]
                return HKDF<SHA512>.deriveKey(inputKeyMaterial: input, salt: Data(),
                    info: Array("SFrame 1.0 Secret \(label) ".utf8) + suffix, outputByteCount: length)
            }
            key = expand("key", 32)
            salt = expand("salt", 12).withUnsafeBytes { Array($0) }
        }
    }
    func open(_ wire: [UInt8]) -> ([UInt8], MediaMarker)? {
        let n = wire.count
        guard n >= 18, n <= 1308 else { return nil }
        var nonce: [UInt8]
        let header, end: Int
        let marker: MediaMarker
        if format == .liveKit {
            guard n > 30, wire[n-2] == 12, wire[n-1] == 0 else { return nil }
            nonce = Array(wire[(n-14)..<(n-2)])
            func word(_ offset: Int) -> UInt32 {
                nonce[offset..<offset+4].reduce(0) { ($0<<8) | UInt32($1) }
            }
            marker = .rtp(word(0),word(4))
            header = 1; end = n-14
        } else {
            guard UInt64(wire[0] >> 4) == kid else { return nil }
            let width = wire[0] & 8 == 0 ? 0 : Int(wire[0] & 7)+1
            header = 1+width; end = n
            guard end > header+16 else { return nil }
            let counter = width == 0 ? UInt64(wire[0] & 7) :
                wire[1..<header].reduce(UInt64(0)) { ($0<<8) | UInt64($1) }
            guard width == 0 || (wire[1] != 0 && counter >= 8) else { return nil }
            nonce = salt
            for i in 0..<8 { nonce[11-i] ^= UInt8(truncatingIfNeeded: counter >> (8*i)) }
            marker = .counter(counter)
        }
        do {
            let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonce),
                ciphertext: wire[header..<(end-16)], tag: wire[(end-16)..<end])
            let payload = try AES.GCM.open(box, using: key, authenticating: wire.prefix(header))
            return ((format == .liveKit ? [wire[0]] : []) + Array(payload), marker)
        } catch { return nil }
    }
}

private func fresh() -> [UInt8] {
    SymmetricKey(size: .bits256).withUnsafeBytes { Array($0) }
}

private func run(_ f: MediaFormat, _ control: Calibration, _ id: UInt64,
                 _ key: [UInt8], _ opposite: [UInt8], _ prior: [UInt8]?) -> [UInt8] {
    let pair = Pair(f,key,id), verifier = Verifier(f,key,id)
    let other = Pair(f,opposite,id == 1 ? 2 : 1)
    let stale = Pair(f,fresh(),id)
    let gate = MediaGate(f,deadline: 35000)
    check(gate.arm(Set(MediaGate.Requirement.allCases), now: 0))
    let decoder = Codec()
    var first = [UInt8](), pcm = [Int16](), observed = 0, delivered = 0, overhead = 0
    if let prior { check(pair.open(prior) == nil && verifier.open(prior) == nil) }
    for (index, packet) in control.encoded.enumerated() {
        let ts = (UInt32.max-9600) &+ UInt32(index*960)
        let source = UInt32(id)
        let marker: MediaMarker = f == .liveKit ? .rtp(source,ts) : .counter(UInt64(index))
        let t = UInt64(index*20)
        let probe = index < 4
        guard let work = gate.begin(probe ? .probe : .signal, marker: marker, now: t) else { check(false); return [] }
        let wire = pair.seal(packet, source: source, timestamp: ts)
        check(gate.finish(work, protected: true, now: t+1))
        if index == 0 { first = wire }
        overhead += wire.count - packet.count
        check(wire.count - packet.count == (f == .liveKit ? 30 : index < 8 ? 17 : 18))
        // Each consumer sees the same bytes. Deliberately clear control packets
        // must be identified by the reference comparison and never authenticated.
        check(packet != wire && verifier.open(packet) == nil && pair.open(packet) == nil)
        check(other.open(wire) == nil && stale.open(wire) == nil)
        for offset in [0, wire.count/2, wire.count-(f == .liveKit ? 15 : 1), wire.count-1] {
            var bad = wire; bad[offset] ^= 1
            check(pair.open(bad) == nil && verifier.open(bad) == nil)
        }
        let short = Array(wire.dropLast())
        check(pair.open(short) == nil && verifier.open(short) == nil)
        guard let (bytes, parsed) = verifier.open(wire), let opened = pair.open(wire) else { check(false); return [] }
        check(bytes == packet && opened == packet && parsed == marker)
        observed += 1
        let result = gate.receive(parsed, authenticated: true, now: t+2)
        check(result == (probe ? .verifiedProbe : .deliver))
        // Reference decoder also consumes probes, but has no playback sink.
        pcm += decoder.decode(opened)
        if probe {
            check(gate.playout == nil)
        } else {
            guard let permit = gate.playout else { check(false); return [] }
            check(gate.render(permit, now: t+3))
            delivered += 1
        }
        check(gate.receive(parsed, authenticated: true, now: t+3) == .discard)
        if index == 3 {
            check(gate.ready(peerReady: true, now: t+4))
            check(gate.activate(peerFinalProbe: parsed, bothActive: true, now: t+5))
        }
    }
    gate.invalidate(.stop)
    check(observed == 55 && delivered == 51 && pcm == control.decoded)
    print("\(f.rawValue) verified=\(observed) probes=4 signalAndTail=\(delivered) extraBytes=\(overhead) decodedEqual=true")
    return first
}

// A fixed transport trace, in milliseconds. It never sleeps or emits audio.
// Delayed/duplicate frames go to a strict monotonic receiver, with a 60 ms playout limit.
private func transport(_ f: MediaFormat?, _ source: Calibration) {
    let key = fresh()
    let pair = f.map { Pair($0,key,1) }
    let verifier = f.map { Verifier($0,key,1) }
    var order = f.map { MediaOrder($0) }
    var queue = [(ms:Int, ordinal:Int, payload:[UInt8])]()
    for i in 0..<source.encoded.count {
        let original = source.encoded[i]
        let wire = pair?.seal(original,source:1,timestamp:UInt32(i*960)) ?? original
        if let verifier { check(verifier.open(wire)?.0 == original) }
        if i == 11 || i == 31 { continue }
        let delay = i==18 ? 42 : i==37 ? 85 : 5 + ((i*7) % 9)
        queue.append((20*i+delay,i,wire))
        if i==23 { queue.append((20*i+delay+1,i,wire)) }
    }
    var delivered = Set<Int>(), late = 0, replay = 0, delays = [Int]()
    var priorDelay: Int?, jitter = 0.0
    for item in queue.sorted(by: { $0.ms < $1.ms }) {
        let i = item.ordinal, delay = item.ms - 20*i
        let expected = source.encoded[i]
        let marker = verifier?.open(item.payload)
        if let pair {
            check(pair.open(item.payload) == expected && marker?.0 == expected)
        } else { check(item.payload == expected) }
        if let previous = priorDelay { jitter += (Double(abs(previous-delay))-jitter)/16 }
        priorDelay = delay
        if delay > 60 { late += 1; continue }
        if let marker {
            if order?.admit(marker.1) != true { replay += 1; continue }
        } else if i <= (delivered.max() ?? -1) { replay += 1; continue }
        check(delivered.insert(i).inserted)
        delays.append(delay)
    }
    check(delivered == Set(0..<55).subtracting([11,18,31,37]) && late==1 && replay==2)
    print("trace \(f?.rawValue ?? "clear") accepted=\(delivered.count) lost=2 late=\(late) reorderedOrDuplicate=\(replay) missingSlots=4 jitterMs=\(jitter) delayMs=\(delays.min()!)...\(delays.max()!)")
}

private func stats(_ units: [UInt64]) -> String {
    let sorted = units.sorted()
    return [50,95,99].map { String(sorted[($0 * sorted.count + 99)/100 - 1]) }.joined(separator: "/")
}

// One process per profile. Same input size, buffer copies and timer for both
// transforms. Codec, cross-checking and scheduler overhead are measured separately.
private func measure(_ f: MediaFormat?, _ source: Calibration) {
    let key = fresh()
    let pair = f.map { Pair($0,key,1) }
    let verifier = f.map { Verifier($0,key,1) }
    let n = 65538
    var seals = [UInt64](), opens = [UInt64]()
    seals.reserveCapacity(n)
    opens.reserveCapacity(n)
    var bytes = 0, transitions = [Int]()
    let cpu = clock(), start = now()
    var first: UInt64 = 0
    for i in 0..<n {
        let pt = source.encoded[4 + i % 50]
        let ts = UInt32(i*960)
        let t0 = now()
        let wire = pair?.seal(pt,source:1,timestamp:ts) ?? pt
        let t1 = now()
        let decoded: [UInt8]? = pair == nil ? wire : pair!.open(wire)
        let t2 = now()
        if i == 0 { first = t2-start }
        check(decoded == pt)
        if i >= 256 && i < 65536 {
            seals.append(t1-t0)
            opens.append(t2-t1)
        }
        let extra = wire.count-pt.count
        bytes += extra
        let expected = f == .liveKit ? 30 : f == .sframe ?
            (i < 8 ? 17 : i < 256 ? 18 : i < 65536 ? 19 : 20) : 0
        check(extra == expected)
        if [0,7,8,255,256,65535,65536].contains(i) {
            if let verifier {
                let parsed = verifier.open(wire)
                check(parsed?.0 == pt && parsed?.1 == (f == .liveKit ? .rtp(1,ts) : .counter(UInt64(i))))
            }
            transitions.append(extra)
        }
    }
    let micros = Double(clock()-cpu)*1e6/Double(CLOCKS_PER_SEC)
    var usage = rusage()
    check(getrusage(RUSAGE_SELF, &usage) == 0)
    print("cost \(f?.rawValue ?? "clear") pairs=\(n) sealNs=\(stats(seals)) openNs=\(stats(opens)) firstPairNs=\(first) cpuUs=\(Int(micros)) peakRSS=\(usage.ru_maxrss) extraBytes=\(bytes) widths=\(transitions)")
}

@main struct ProtectedMediaHarness {
    static func main() {
        if CommandLine.arguments.count == 2 {
            let profile = CommandLine.arguments[1]
            let format = MediaFormat(rawValue: profile)
            check(profile == "clear" || format != nil)
            let raw = FileHandle.standardInput.readDataToEndOfFile()
            check(raw.count == 96000)
            let source = Calibration(raw.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) })
            measure(format,source)
            return
        }
        check(CommandLine.arguments.count == 1)
        check(frame_vector() == 1)
        print("RFC9605 C.3 suite 5, metadata and exhaustion passed")
        let raw = FileHandle.standardInput.readDataToEndOfFile()
        check(raw.count == 192000)
        let ints = raw.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        let controls = [Calibration(Array(ints.prefix(48000))), Calibration(Array(ints.suffix(48000)))]
        for c in controls { transport(nil,c) }
        for f in MediaFormat.allCases {
            for c in controls { transport(f,c) }
            var prior: [[UInt8]?] = [nil,nil]
            for _ in 0..<2 {
                let keys = [fresh(),fresh()]
                for i in 0..<2 {
                    prior[i] = run(f, controls[i], UInt64(i+1), keys[i], keys[1-i], prior[i])
                }
            }
        }
    }
}
