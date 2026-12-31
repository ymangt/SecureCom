#if !targetEnvironment(simulator) || !SC_OBSERVER
#error("Only the separately linked synthetic simulator observer may compile this file")
#endif
import CryptoKit
import Foundation
import Synchronization

// An independent RFC 9605 suite 5 implementation for synthetic evidence.
// No key, wire payload, compressed frame or identifier goes to the driver.
private struct Reference {
    let key: SymmetricKey
    let salt: Data

    init(_ secret: UnsafeRawBufferPointer, _ slot: UInt32) {
        let ikm = SymmetricKey(data:secret)
        func derive(_ label:String,_ width:Int) -> SymmetricKey {
            var info = Data("SFrame 1.0 Secret \(label) ".utf8)
            withUnsafeBytes(of:UInt64(slot).bigEndian) { info.append(contentsOf:$0) }
            info += [0,5]
            return HKDF<SHA512>.deriveKey(inputKeyMaterial:ikm,info:info,outputByteCount:width)
        }
        key = derive("key",32)
        salt = derive("salt",12).withUnsafeBytes { Data($0) }
    }

    func open(_ bytes:Data) -> Data? {
        guard let h=bytes.first else { return nil }
        let prefix = h&8 == 0 ? 1 : Int(h&7)+2
        guard prefix <= 4, bytes.count>prefix+16 else { return nil }
        let ctr = prefix==1 ? UInt64(h&7) : bytes[1..<prefix].reduce(UInt64(0)) { ($0<<8)|UInt64($1) }
        guard ctr<1<<20, prefix==1 || (bytes[1] != 0 && ctr>=8) else { return nil }
        var nonce=salt
        for i in 0..<8 { nonce[11-i] ^= UInt8(truncatingIfNeeded:ctr>>(8*i)) }
        do {
            let box = try AES.GCM.SealedBox(nonce:AES.GCM.Nonce(data:nonce),
                ciphertext:bytes.dropFirst(prefix).dropLast(16),tag:bytes.suffix(16))
            return try AES.GCM.open(box,using:key,authenticating:bytes.prefix(prefix))
        } catch { return nil }
    }
}

private struct Session {
    let tx,rx,wrong: Reference
    var blank=Data()
    var next=0
    var pending=Data()
}
private struct Observations {
    var sessions=[UInt32:Session]()
    var rows=Data()
    var failed=false
    var stops=[UInt32:(UInt64,UInt64)]()

    // Only timed trials use these records. A send stamp immediately
    // follows its digest under the same lock. Stop stamps form a trailer.
    // Write nanoseconds, so that the reader can apply limits in real time.
    mutating func timing(_ generation: UInt32, _ kind: UInt8, _ first: UInt64, _ last: UInt64) {
        guard first>0, last>=first, rows.count<42*24000 else { failed=true; return }
        var scale=mach_timebase_info_data_t()
        mach_timebase_info(&scale)
        rows.append(UInt8(generation))
        rows.append(kind)
        for ticks in [first,last] {
            let ns=ticks*UInt64(scale.numer)/UInt64(scale.denom)
            withUnsafeBytes(of:ns.bigEndian) { rows.append(contentsOf:$0) }
        }
        rows.append(Data(count:24))
    }

    mutating func observe(_ g: UInt32,_ slot: UInt32,_ kind: UInt32,
                          _ bytes:UnsafeRawBufferPointer,_ aux:UnsafeRawBufferPointer,_ ticks:UInt64) -> Bool {
        guard (1...8).contains(g), (1...2).contains(slot), rows.count<42*24000 else { return false }
        if kind == 0 {
            guard bytes.count==32, aux.count==32, sessions[g]==nil else { return false }
            sessions[g]=Session(tx:Reference(bytes,slot),rx:Reference(aux,3-slot),
                                wrong:Reference(aux,slot))
            return true
        }
        guard var state=sessions[g] else { return false }
        let wire=Data(bytes)
        var digest=Data(repeating:0,count:32)
        var ordinal=0
        var code=kind
        switch kind {
        case 1:
            state.blank=Data([0xf8,0xff,0xfe])+Data(repeating:0,count:77)+wire
            digest=Data(SHA256.hash(data:state.blank))
        case 2:
            guard let h=wire.first, h>>4==slot, let plain=state.tx.open(wire),
                  plain.elementsEqual(aux), state.rx.open(wire)==nil, state.wrong.open(wire)==nil,
                  sessions[g-1]?.tx.open(wire)==nil else { return false }
            let width = h&8 == 0 ? 0 : Int(h&7)+1
            ordinal = width==0 ? Int(h&7) : wire[1...width].reduce(0) { ($0<<8)|Int($1) }
            guard ordinal==state.next else { return false }
            state.next += 1
            var altered=wire
            altered[altered.count-1] ^= 1
            guard state.tx.open(altered)==nil, state.tx.open(Data(wire.dropLast()))==nil else { return false }
            digest=Data(SHA256.hash(data:wire))
        case 14,15,16: guard wire.isEmpty && aux.isEmpty else { return false }
        case 3,13: guard bytes.isEmpty, !aux.isEmpty else { return false }
        case 4,5,6: digest=Data(SHA256.hash(data:wire))
        case 7,8:
            digest=Data(SHA256.hash(data:wire))
            if wire==state.blank {
                guard kind==8 else { return false }
                code=12
            } else {
                guard let h=wire.first, h>>4==3-slot, let plain=state.rx.open(wire),
                      sessions[g-1]?.rx.open(wire)==nil else { return false }
                if kind==7 {
                    guard plain.elementsEqual(aux), state.pending.isEmpty else { return false }
                    state.pending=digest
                }
            }
        case 9,10,11:
            guard !state.pending.isEmpty else { return false }
            digest=state.pending
            state.pending.removeAll()
        default: return false
        }
        sessions[g]=state
        rows.append(UInt8(g))
        rows.append(UInt8(code))
        withUnsafeBytes(of:UInt32(ordinal).bigEndian) { rows.append(contentsOf:$0) }
        var scale=mach_timebase_info_data_t()
        mach_timebase_info(&scale)
        let us=ticks*UInt64(scale.numer)/UInt64(scale.denom)/1000
        withUnsafeBytes(of:UInt32(clamping:us).bigEndian) { rows.append(contentsOf:$0) }
        rows += digest
        return true
    }
}
private let ledger=Mutex(Observations())
@_cdecl("sc_fixture_observe")
func record(_ g: UInt32,_ slot:UInt32,_ code:UInt32,
            _ a:UnsafeRawPointer?,_ an:Int,_ b:UnsafeRawPointer?,_ bn:Int,_ ticks:UInt64,
            _ first:UInt64,_ last:UInt64) {
    ledger.withLock { state in
        if !state.observe(g,slot,code,UnsafeRawBufferPointer(start:a,count:an),
                          UnsafeRawBufferPointer(start:b,count:bn),ticks) { state.failed=true; return }
        if code == 4 && (first != 0 || last != 0) { state.timing(g,18,first,last) }
    }
}

// Overlapping stops can return out of order. Take the earliest entry
// and earliest return, not the most recent teardown notification.
@_cdecl("sc_fixture_stopped")
func recordStop(_ g: UInt32,_ first: UInt64,_ last: UInt64) {
    ledger.withLock { state in
        guard (1...8).contains(g), first>0, last>=first else { state.failed=true; return }
        let prior=state.stops[g] ?? (first,last)
        state.stops[g]=(min(first,prior.0),min(last,prior.1))
    }
}

func finishEvidence() -> Data? {
    ledger.withLock { state in
        defer { state=Observations() }
        guard !state.failed, !state.rows.isEmpty, state.sessions.values.allSatisfy({ $0.pending.isEmpty })
        else { return nil }
        for g in state.stops.keys.sorted() {
            guard let (first,last)=state.stops[g] else { return nil }
            state.timing(g,19,first,last)
        }
        return state.failed ? nil : state.rows
    }
}

// Scope the fixture-only end of input to one generation. Never stop or
// change the receiver while the last packets are still crossing the SFU.
private let finiteInput = Mutex<UInt32>(0)
@_cdecl("sc_fixture_has_input")
func hasInput(_ g:UInt32) -> Int32 {
    finiteInput.withLock { $0 < g ? 1 : 0 }
}
func endInput(_ g:UInt32) -> Bool {
    finiteInput.withLock { value in
        guard g == value + 1 else { return false }
        value = g
        return true
    }
}
