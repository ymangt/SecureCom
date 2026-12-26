"""Extra, keyless observations for the unchanged public package only."""
from pathlib import Path
import runpy

# Keep the original socket and relay record definitions. Additional kinds
# use the same fixed-size framing. No payload or room secret goes to the pipe.
legacy = Path(__file__).resolve().parents[1] / "Mandatory/relay.py"
patch = runpy.run_path(str(legacy))["patch"]
room = "pkg/rtc/room.go"
patch(room, "import (\n", 'import (\n    "github.com/livekit/livekit-server/pkg/sfu/pacer"\n')
patch(room, "\treturn &livekit.JoinResponse{\n\t\tRoom:        r.ToProto(),",
      "\tpacer.ObserveIndicator(r.trailer)\n\treturn &livekit.JoinResponse{\n\t\tRoom:        r.ToProto(),")

pacer = "pkg/sfu/pacer/base.go"
patch(pacer, "        makeReceipt(&packet.Header,packet.Payload).emit(kind)",
      """        if kind == 7 { observeProtectedHeader(packet) }
        makeReceipt(&packet.Header,packet.Payload).emit(kind)""")
with Path(pacer).open("a") as out:
    out.write("""
// 8 is the exact room silence indicator digest. 9 and 10 are the two
// canonical slot headers, 11 is a clear or unsupported payload shape.
// Only an endpoint with the right keys can authenticate a frame.
func ObserveIndicator(trailer []byte) {
    if len(trailer) == 0 || len(trailer)>128 { os.Exit(77) }
    b := make([]byte, 80, 80+len(trailer))
    b[0], b[1], b[2] = 0xf8, 0xff, 0xfe
    makeReceipt(&rtp.Header{SSRC:1},append(b,trailer...)).emit(8)
}
func protectedHeader(p []byte) (byte,uint32) {
    if len(p)<18 { return 11,0 }
    id := p[0]>>4
    if id!=1 && id!=2 { return 11,0 }
    width := 0
    c := uint32(p[0]&7)
    if p[0]&8 != 0 {
        width = int(c)+1
        if width>3 || len(p)<18+width || p[1]==0 || (width==1 && p[1]<8) { return 11,0 }
        c=0
        for _,v:=range p[1:1+width] { c = c*256+uint32(v) }
    }
    if c>=1<<20 || len(p)>1017+width { return 11,0 }
    return 8+id,c
}
func observeProtectedHeader(packet *rtp.Packet) {
    kind,c:=protectedHeader(packet.Payload)
    makeReceipt(&rtp.Header{SSRC:c+1,SequenceNumber:uint16(len(packet.Payload))},packet.Payload).emit(kind)
}
func init() {
    // Known clear Opus, malformed long header and a canonical shape.
    p:=make([]byte,80)
    p[0],p[1],p[2]=0xf8,0xff,0xfe
    if k,_:=protectedHeader(p); k!=11 { os.Exit(78) }
    p[0],p[1]=0x18,1
    if k,_:=protectedHeader(p); k!=11 { os.Exit(79) }
    p[0],p[1]=0x28,8
    if k,c:=protectedHeader(p); k!=10 || c!=8 { os.Exit(80) }
}
""")
