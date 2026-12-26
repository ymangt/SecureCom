// Loopback-only synthetic WebRTC peer. Never print SDP, packet data, keys or PCM.
package main

/*
#include "opus.h"
*/
import "C"

import (
	"bytes"
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/hkdf"
	"crypto/rand"
	"crypto/sha256"
	"encoding/binary"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"strings"
	"sync"
	"time"
	"unsafe"

	"github.com/pion/webrtc/v4"
)

func must(ok bool, stage string) {
	if !ok {
		fmt.Fprintln(os.Stderr, "observer failed:", stage)
		os.Exit(1)
	}
}
func frameKey(base []byte) cipher.AEAD {
	key, e := hkdf.Key(sha256.New, base, []byte("LKFrameEncryptionKey"), string(make([]byte, 128)), 32)
	must(e == nil, "HKDF")
	block, e := aes.NewCipher(key)
	must(e == nil, "AES")
	gcm, e := cipher.NewGCM(block)
	must(e == nil, "GCM")
	return gcm
}
func open(a cipher.AEAD, p []byte) ([]byte, bool) {
	n := len(p)
	if n <= 30 || p[n-2] != 12 || p[n-1] != 0 {
		return nil, false
	}
	msg, err := a.Open(nil, p[n-14:n-2], p[1:n-14], p[:1])
	if err != nil {
		return nil, false
	}
	return append([]byte{p[0]}, msg...), true
}
func seal(a cipher.AEAD, pt []byte, ctr uint32) []byte {
	iv := make([]byte, 12)
	binary.BigEndian.PutUint32(iv, 0x1201)
	binary.BigEndian.PutUint32(iv[4:], ctr*960)
	binary.BigEndian.PutUint32(iv[8:], ctr*959)
	msg := a.Seal([]byte{pt[0]}, iv, pt[1:], pt[:1])
	return append(append(msg, iv...), 12, 0)
}
func send(w io.Writer, b []byte) {
	must(binary.Write(w, binary.BigEndian, uint32(len(b))) == nil, "pipe length")
	n, e := w.Write(b)
	must(n == len(b) && e == nil, "pipe body")
}
func recv(r io.Reader) []byte {
	var n uint32
	if binary.Read(r, binary.BigEndian, &n) != nil || n == 0 || n > 100000 {
		return nil
	}
	buf := make([]byte, n)
	_, e := io.ReadFull(r, buf)
	if e != nil {
		return nil
	}
	return buf
}
func main() {
	must(len(os.Args) >= 4, "simulator, path and modes required")
	pcm, e := io.ReadAll(io.LimitReader(os.Stdin, 96001))
	must(e == nil && len(pcm) == 96000, "fixture")
	for _, mode := range os.Args[3:] {
		run(mode, pcm)
	}
}
func run(mode string, pcm []byte) {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	child := exec.CommandContext(ctx, "xcrun", "simctl", "spawn", os.Args[1], os.Args[2], mode)
	var diagnostic bytes.Buffer
	child.Stderr = &diagnostic
	w, e := child.StdinPipe()
	must(e == nil, "input")
	defer w.Close()
	r, e := child.StdoutPipe()
	must(e == nil, "output")
	must(child.Start() == nil, "spawn")
	a := make([]byte, 32)
	b := make([]byte, 32)
	rand.Read(a)
	rand.Read(b)
	tx, rx := frameKey(a), frameKey(b)
	other := make([]byte, 32)
	rand.Read(other)
	stale := frameKey(other)
	send(w, a)
	send(w, b)
	send(w, pcm)
	offer := recv(r)
	if offer == nil {
		child.Wait()
		showError(diagnostic.String())
		must(false, "offer")
	}
	var settings webrtc.SettingEngine
	settings.SetIncludeLoopbackCandidate(true)
	settings.SetIPFilter(func(ip net.IP) bool { return ip.IsLoopback() })
	settings.SetNetworkTypes([]webrtc.NetworkType{webrtc.NetworkTypeUDP4})
	codec := webrtc.RTPCodecCapability{MimeType: webrtc.MimeTypeOpus, ClockRate: 48000, Channels: 2, SDPFmtpLine: "minptime=10;useinbandfec=1"}
	media := &webrtc.MediaEngine{}
	must(media.RegisterCodec(webrtc.RTPCodecParameters{RTPCodecCapability: codec, PayloadType: 111}, webrtc.RTPCodecTypeAudio) == nil, "codec")
	pc, e := webrtc.NewAPI(webrtc.WithSettingEngine(settings), webrtc.WithMediaEngine(media)).NewPeerConnection(webrtc.Configuration{})
	must(e == nil, "create")
	defer pc.Close()
	back, e := webrtc.NewTrackLocalStaticRTP(codec, "return", "fixture")
	must(e == nil, "track")
	_, e = pc.AddTrack(back)
	must(e == nil, "add")
	var mu sync.Mutex
	var authenticated, plain, invalid, negative, signal, nativeExtra int
	var first, last bool
	var previous uint16
	var stamp uint32
	var seen = make(map[string]bool)
	compare := newComparison()
	defer compare.close()
	var code C.int
	decoder := C.opus_decoder_create(48000, 1, &code)
	must(code == 0 && decoder != nil, "decoder")
	defer C.opus_decoder_destroy(decoder)
	stopped := false
	pc.OnTrack(func(t *webrtc.TrackRemote, _ *webrtc.RTPReceiver) {
		for {
			pkt, _, err := t.ReadRTP()
			if err != nil {
				return
			}
			mu.Lock()
			if stopped {
				mu.Unlock()
				return
			}
			p := pkt.Payload
			pt, valid := open(tx, p)
			if authenticated+plain+invalid == 0 {
				first = valid
			} else if pkt.SequenceNumber != previous+1 || pkt.Timestamp != stamp+960 {
				invalid++
			}
			previous, stamp = pkt.SequenceNumber, pkt.Timestamp
			last = valid
			if valid {
				authenticated++
				nativeExtra += len(p) - len(pt)
				compare.verify(pt)
				iv := string(p[len(p)-14 : len(p)-2])
				if seen[iv] {
					invalid++
				}
				seen[iv] = true
				altered := bytes.Clone(p)
				altered[len(p)-15] ^= 1
				_, wrong := open(rx, p)
				_, bad := open(tx, altered)
				if wrong || bad {
					invalid++
				} else {
					negative++
				}
			} else if mode == "clear" || mode == "late" || mode == "disabled" {
				// Only the deliberate clear controls may enter the isolated reference decoder.
				pt = p
				plain++
			} else {
				invalid++
				mu.Unlock()
				continue
			}
			var out [960]int16
			if len(pt) == 0 || C.opus_decode(decoder, (*C.uchar)(unsafe.Pointer(&pt[0])), C.int(len(pt)), (*C.short)(unsafe.Pointer(&out[0])), 960, 0) != 960 {
				invalid++
			} else {
				for _, v := range out {
					if v > 500 || v < -500 {
						signal++
						break
					}
				}
			}
			if valid {
				pkt.Payload = seal(rx, pt, uint32(authenticated))
				if mode == "wrong" {
					pkt.Payload = seal(stale, pt, uint32(authenticated))
				}
				if mode == "altered" {
					pkt.Payload[len(pkt.Payload)-15] ^= 1
				}
				if back.WriteRTP(pkt) != nil {
					invalid++
				}
			}
			mu.Unlock()
		}
	})
	must(pc.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeOffer, SDP: string(offer)}) == nil, "remote")
	answer, e := pc.CreateAnswer(nil)
	must(e == nil, "answer")
	gathered := webrtc.GatheringCompletePromise(pc)
	must(pc.SetLocalDescription(answer) == nil, "local")
	select {
	case <-gathered:
	case <-ctx.Done():
		must(false, "ICE timeout")
	}
	sdp := pc.LocalDescription().SDP
	must(strings.Contains(sdp, "127.0.0.1") && strings.Contains(sdp, "a=candidate:"), "loopback ICE")
	send(w, []byte(sdp))
	result := recv(r)
	err := child.Wait()
	if err != nil || len(result) != 8 {
		showError(diagnostic.String())
		must(false, "native device or connection")
	}
	renders := binary.BigEndian.Uint32(result)
	active := binary.BigEndian.Uint32(result[4:])
	pc.Close()
	mu.Lock()
	defer mu.Unlock()
	stopped = true
	fmt.Printf("%s authenticated=%d clear=%d invalid=%d negativePairs=%d signal=%d firstProtected=%t lastProtected=%t sinkCallbacks=%d active=%d\n", mode, authenticated, plain, invalid, negative, signal, first, last, renders, active)
	must(int(compare.counter) == authenticated && nativeExtra == authenticated*30, "format comparison coverage")
	if authenticated > 0 {
		fmt.Printf("matchedOpus=%d nativeExtra=%d sframeExtra=%d\n", authenticated, nativeExtra, compare.extra)
	}
	must(invalid == 0 && negative == authenticated && renders > 0, "wire validation")
	if mode != "missing" && mode != "required" {
		must(authenticated+plain == 70, "incomplete 20 ms stream")
	}
	switch mode {
	case "clear":
		must(plain >= 30 && authenticated == 0 && signal > 15 && active == 0, "clear detector")
	case "late":
		must(plain > 0 && authenticated > 0 && !first && last && active > 0, "late attachment")
	case "disabled":
		must(plain > 0 && authenticated > 0 && first && !last && active > 0, "disable")
	case "missing", "required":
		must(plain+authenticated == 0 && active == 0, "missing")
	case "wrong", "altered", "early", "parked":
		must(plain == 0 && authenticated == 70 && signal > 15 && first && last &&
			(active > 0) == (mode == "early" || mode == "parked"), "protected stream")
	default:
		must(false, "unknown mode")
	}
}
func showError(s string) {
	for _, line := range strings.Split(s, "\n") {
		if strings.HasPrefix(line, "Native fixture failed at ") || strings.Contains(line, "Library not loaded:") {
			fmt.Fprintln(os.Stderr, line[:min(len(line), 85)])
		}
	}
}
