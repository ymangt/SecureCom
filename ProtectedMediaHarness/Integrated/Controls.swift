import Foundation

@main struct Controls {
    typealias V = ApprovalV3
    typealias C = MediaControl
    static func main() throws {
        for origin in ["wss://media.invalid","wss://192.168.1.20:4849","wss://test-a.example:65535"] {
            precondition(Deployment.accepts(approval:"https://app.invalid:8443",media:origin))
        }
        for bad in ["","ws://127.0.0.1:8080","wss://MEDIA.invalid","wss://media.invalid/",
                    "wss://u:p@media.invalid","wss://media.invalid?key=none","wss://media.invalid#x",
                    "wss://m..n","wss://x.:3344","wss://x:443","wss://x:0","wss://x:0009",
                    "wss://é.test","wss://-x","wss://x-","wss://x:65536","wss://x%2ecom"] {
            precondition(!Deployment.accepts(approval:"https://app.invalid:8443",media:bad))
        }
        for bad in ["http://app.invalid:8443","https://app.invalid","https://app.invalid:1023",
                    "https://app.invalid:65536","http://127.0.0.1:8787","https://app.invalid:8443/"] {
            precondition(!Deployment.accepts(approval:bad,media:"wss://m.invalid"))
        }
        let start = ContinuousClock.now
        for trial in 0...9 {
            var progress = ReceiverProgress()
            func sample(_ count: UInt64, _ request: Int, _ response: Int, _ change: Int = 0) throws {
                try progress.observe(id:change == 1 ? "other":"one", source:change == 2 ? 77:42,
                    stamp:change == 3 ? .nan : change == 4 ? 0:Double(count),
                    packets:change == 5 ? 0:count,authenticated:change == 6 ? 0:count,
                    started:start.advanced(by:.milliseconds(request)),
                    completed:start.advanced(by:.milliseconds(response)))
            }
            try sample(1,0,2)
            try sample(2,10,230)
            try sample(3,231,232)
            try sample(4,329,330)
            precondition(!progress.complete)
            if trial == 0 {
                try sample(5,330,331)
                precondition(progress.complete)
                try progress.requireFresh(at:start.advanced(by:.milliseconds(1329)))
                do {
                    try progress.requireFresh(at:start.advanced(by:.milliseconds(1330)))
                    preconditionFailure("stale read")
                } catch is ReceiverProgress.Invalid {}
            } else if trial == 9 {
                try sample(4,340,350)
                precondition(!progress.complete)
            } else {
                do {
                    try sample(5,330,trial == 7 ? 1330 : trial == 8 ? 329:334,trial)
                    preconditionFailure("invalid receiver progress")
                } catch is ReceiverProgress.Invalid {}
            }
        }
        let t = Data(0..<32)
        for n in UInt32(1)...3 {
            let id: String? = n == 1 ? nil : "11111111-1111-4111-8111-11111111111\(n)"
            let r = try C.recovery(id)
            let g = try V.generation(t,number:n,recovery:id)
            let sids = ["TR_slot1", "TR_slot2"]
            let b = try C.tracks(g,sids)
            precondition((try? C.tracks(g,[sids[0],sids[0]])) == nil)
            precondition((try? C.tracks(g,sids.reversed())) != b)
            for slot in UInt8(1)...2 {
                let local = try C(slot:slot,transcript:t)
                let remote = try C(slot:3-slot,transcript:t)
                let active = b + Data([slot])
                let ctr = V.be(slot == 1 ? UInt64(7) : 65536)
                let receipt = b + V.be(UInt64(7)) + V.be(UInt64(65536))
                let controls: [(C.Kind,UInt32,Data,Data)] = [
                    (.confirm,0,Data(),Data()),(.accept,0,Data(),Data()),
                    (.start,n,r,Data()),(.match,n,r,Data()),
                    (.track,n,g,try C.sid(sids[Int(slot)-1])),(.armed,n,b,Data()),
                    (.ready,n,b,Data()),(.active,n,active,ctr),(.receipt,n,receipt,Data()),
                    (.pause,n,Data(),Data()),(.parked,n,Data(),Data()),
                    (.tokenDone,n,Data(),Data()),(.available,n,r,Data()),(.close,n,Data(),Data())
                ]
                var coalesced=Data()
                for (kind,gen,prefix,tail) in controls {
                    let frame = try local.encode(kind,gen,prefix+tail)
                    print(frame.base64EncodedString())
                    coalesced+=frame
                    let suffix = kind == .active ? 8 : 0
                    var buffered=Data()
                    for byte in frame {
                        buffered.append(byte)
                        let deferred = try remote.take(&buffered,kind,gen,prefix,suffix:suffix,waiting:true)
                        precondition(deferred == nil)
                    }
                    var doubled=buffered+buffered
                    do {
                        _ = try remote.take(&doubled,kind,gen,prefix,suffix:suffix,waiting:true)
                        preconditionFailure("accepted a second early control")
                    } catch is C.Invalid {}
                    let parsed = try remote.take(&buffered,kind,gen,prefix,suffix:suffix)
                    let expected = kind == .track ? Data(tail.dropFirst(2)) : tail
                    precondition(parsed == expected && buffered.isEmpty)
                    for i in 0..<(40+prefix.count) {
                        var bad=frame
                        if kind == .active && i == 2 { bad[i]=13 } else { bad[i]^=0x80 }
                        do {
                            _ = try remote.take(&bad,kind,gen,prefix,suffix:suffix)
                            preconditionFailure("accepted a changed length or binding")
                        } catch is C.Invalid {}
                    }
                }
                for (kind,gen,prefix,_) in controls {
                    let got = try remote.take(&coalesced,kind,gen,prefix,suffix:kind == .active ? 8 : 0)
                    precondition(got != nil)
                }
                precondition(coalesced.isEmpty)
            }
        }
        for bad in ["", "x\n", "é", "a b", String(repeating:"x",count:129)] {
            precondition((try? C.sid(bad)) == nil)
        }
    }
}
