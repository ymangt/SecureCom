"""Instrument only a private copy of the verified loopback server."""
from pathlib import Path


def patch(path, tag, replacement):
    src = Path(path)
    text = src.read_text()
    if text.count(tag) != 1:
        raise RuntimeError(f"unexpected LiveKit source layout in {path}")
    src.write_text(text.replace(tag, replacement))


pacer = "pkg/sfu/pacer/base.go"
patch(pacer, 'import (\n\t"errors"', '''import (
    "crypto/sha256"
    "encoding/binary"
    "os"
    "errors"''')
tag = "\twritten, err = p.WriteStream.WriteRTP(p.Header, p.Payload)"
patch(pacer, tag, """    packetReceipt := makeReceipt(p.Header, p.Payload)
""" + tag + """
    if err == nil && written > 0 && len(p.Payload) != 0 {
        packetReceipt.emit(2)
    } else if len(p.Payload) != 0 {
        packetReceipt.emit(5)
    }""")
with Path(pacer).open("a") as out:
    out.write("""
// Emitted through a private socket only in the two-client loopback fixture.
// Never send identifiers, keys, media bytes or SDP to log output.
var receipts = os.NewFile(3, "local-test-pipe")

func init() {
    if len(os.Args) != 3 || os.Args[1] != "--config" || os.Args[2] != "/dev/stdin" ||
        os.Getenv("SC_LOOPBACK_RECEIPTS") != "1" || receipts == nil {
        os.Exit(71)
    }
    if info, err := receipts.Stat(); err != nil || info.Mode()&os.ModeSocket == 0 {
        os.Exit(72)
    }
}

type receipt [39]byte

func makeReceipt(header *rtp.Header, payload []byte) (r receipt) {
    binary.BigEndian.PutUint32(r[1:5],header.SSRC)
    binary.BigEndian.PutUint16(r[5:7],header.SequenceNumber)
    digest := sha256.Sum256(payload)
    copy(r[7:],digest[:])
    return
}

func (r receipt) emit(kind byte) {
    r[0] = kind
    if n,err := receipts.Write(r[:]); err != nil || n != len(r) {
        os.Exit(73)
    }
}

func ObserveDowntrack(packet *rtp.Packet, kind byte) {
    if len(packet.Payload) != 0 {
        makeReceipt(&packet.Header,packet.Payload).emit(kind)
    }
}
""")
tag = "func (d *DownTrack) WriteRTP(extPkt *buffer.ExtPacket, layer int32) int32 {"
tag += "\n\tif !d.writable.Load() {"
patch("pkg/sfu/downtrack.go", tag, tag.replace("\n", "\n\tpacer.ObserveDowntrack(extPkt.Packet, 1)\n")
      + "\n\t\tpacer.ObserveDowntrack(extPkt.Packet, 4)")

# Emit only inside the actual locked mute branch, before returning shouldDrop.
forwarder = "pkg/sfu/forwarder.go"
patch(forwarder, "import (\n", 'import (\n    "github.com/livekit/livekit-server/pkg/sfu/pacer"\n')
tag = """func (f *Forwarder) GetTranslationParams(extPkt *buffer.ExtPacket, layer int32) (TranslationParams, error) {
	f.lock.Lock()
	defer f.lock.Unlock()

	if f.muted || f.pubMuted {"""
patch(forwarder, tag, tag + "\n\t\tpacer.ObserveDowntrack(extPkt.Packet, 3)")

# During a forced room close the upstream buffer can still have packets
# after its last subscriber has left. Observe both sides of fanout.
receiver = "pkg/sfu/receiver_base.go"
patch(receiver, "import (\n", 'import (\n    "github.com/livekit/livekit-server/pkg/sfu/pacer"\n')
tag = "writeCount := sfuutils.BroadcastRTP(r.downTrackSpreader, extPkt, spatialLayer)"
patch(receiver, tag, tag + """
        if writeCount == 0 {
            pacer.ObserveDowntrack(extPkt.Packet, 6)
        }""")
buffer = "pkg/sfu/buffer/buffer.go"
patch(buffer, "import (\n", 'import (\n    "github.com/livekit/livekit-server/pkg/sfu/pacer"\n')
tag = """err = rtpPacket.Unmarshal(pkt)
	if err != nil {
		return
	}"""
patch(buffer, tag, tag + "\n\tpacer.ObserveDowntrack(rtpPacket, 7)")

# A forced room deletion can retire Pion before Buffer.Write. Only the
# fixed RTP header of loopback media goes to this separate private pipe.
mux = "../ice/udp_mux.go"
tag = "func (m *UDPMuxDefault) connWorker() { //nolint:cyclop"
patch(mux, tag, 'var fixtureSocket = os.NewFile(4, "local-header-pipe")\n\n' + tag + """
    observer := fixtureSocket
    if observer == nil || os.Getenv("SC_LOOPBACK_RECEIPTS") != "1" {
        os.Exit(74)
    }
    if info, err := observer.Stat(); err != nil || info.Mode()&os.ModeSocket == 0 {
        os.Exit(75)
    }""")
tag = "\t\tsrcAddr := canonicalAddrPort(srcAddrPort)"
patch(mux, tag, tag + """
        local, localUDP := m.params.UDPConn.LocalAddr().(*net.UDPAddr)
        if n >= 12 && localUDP && local.IP.IsLoopback() && buf[0] >> 6 == 2 && (buf[1] < 192 || buf[1] > 223) {
            if n, err := observer.Write(buf[:12]); err != nil || n != 12 {
                os.Exit(76)
            }
        }""")
