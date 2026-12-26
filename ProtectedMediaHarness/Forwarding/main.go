// Test-only forwarding comparison. Each process has two local room endpoints.
// Only synthetic payloads enter the room. Keys never enter a publication.
package main

/*
#include "../FrameBridge.h"
*/
import "C"

import (
	"bytes"
	"crypto/rand"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"sort"
	"time"
	"unsafe"

	"github.com/livekit/protocol/livekit"
	lksdk "github.com/livekit/server-sdk-go/v2"
	"github.com/pion/rtp"
	"github.com/pion/webrtc/v4"
)

const frames = 55
const interval = time.Second / 50

func require(ok bool, stage string) {
	if !ok {
		fmt.Println("STOP stage=" + stage)
		os.Exit(1)
	}
}

type input struct {
	Port    uint16
	Tokens  [2]string
	Samples [2][]byte
	Profile string
}

type packet struct {
	payload []byte
	at      time.Time
}
type direction struct {
	track            *lksdk.LocalTrack
	pair, wrong      *C.FramePair
	source, sink     *C.AudioCodec
	incoming         chan packet
	plain, protected [frames][]byte
	times            [frames]time.Time
	control          [frames][960]int16
}

func cipher(sf bool, id int) *C.FramePair {
	var secret [32]byte
	rand.Read(secret[:])
	var flag C.int
	if sf {
		flag = 1
	}
	p := C.frame_create(flag, (*C.uint8_t)(&secret[0]), C.uint64_t(id))
	require(p != nil, "key")
	return p
}
func ptr(data []byte) *C.uint8_t { return (*C.uint8_t)(&data[0]) }
func decode(codec *C.AudioCodec, data []byte) (samples [960]int16) {
	n := C.audio_decode(codec, ptr(data), C.int(len(data)), (*C.int16_t)(&samples[0]))
	require(n == 960, "decode")
	return
}
func prepare(samples []byte, profile string, id int) *direction {
	require(len(samples) == 96000, "source")
	d := &direction{incoming: make(chan packet, frames+200), source: C.audio_create(), sink: C.audio_create()}
	require(d.source != nil && d.sink != nil, "codec")
	if profile != "clear" {
		d.pair = cipher(profile == "sframe", id)
		d.wrong = cipher(profile == "sframe", id)
	}
	// Match the independent Swift control, four probes and one tail packet.
	padded := make([]byte, frames*1920)
	copy(padded[4*1920:], samples)
	for i := range frames {
		opus := make([]byte, 1275)
		n := C.audio_encode(d.source, (*C.int16_t)(unsafe.Pointer(&padded[i*1920])), ptr(opus), 1275)
		require(n == 160, "encode")
		d.plain[i] = opus[:n]
		d.control[i] = decode(d.source, d.plain[i])
		d.protected[i] = d.plain[i]
		if d.pair != nil {
			wire := make([]byte, 1308)
			size := C.frame_seal(d.pair, ptr(opus), n, C.uint32_t(id), C.uint32_t((i+1)*960), ptr(wire), 1308)
			require(size > n && size <= 1308, "seal")
			d.protected[i] = wire[:size]
		}
	}
	return d
}
func (d *direction) close() {
	C.audio_free(d.source)
	C.audio_free(d.sink)
	C.frame_free(d.pair)
	C.frame_free(d.wrong)
}
func (d *direction) verify(profile string, slot int, trailer []byte) {
	// Exact OpusSilenceFrame from LiveKit 1.14.1 pkg/sfu/downtrack.go.
	// Exclude these server messages before decode and never count them as media.
	silence := make([]byte, 80)
	copy(silence, []byte{0xf8, 0xff, 0xfe})
	if d.pair != nil {
		require(len(trailer) > 0, "trailer")
		silence = append(silence, trailer...)
	}
	delays := make([]int, frames)
	extra, excluded := 0, 0
	for i := 0; i < frames; {
		var arrival packet
		select {
		case arrival = <-d.incoming:
		case <-time.After(2 * time.Second):
			fmt.Printf("COUNT slot=%d received=%d\n", slot, i)
			require(false, "timeout")
		}
		wire := arrival.payload
		if bytes.Equal(wire, silence) {
			excluded++
			require(excluded <= 200, "silence")
			continue
		}
		require(bytes.Equal(wire, d.protected[i]), "forwarding")
		delays[i] = int(arrival.at.Sub(d.times[i]).Microseconds())
		require(delays[i] >= 0, "ordering")
		plain := wire
		if d.pair != nil {
			out := make([]byte, 1308)
			n := C.int(len(wire))
			require(C.frame_open(d.wrong, ptr(wire), n, ptr(out), 1308) < 0, "negative")
			length := C.frame_open(d.pair, ptr(wire), n, ptr(out), 1308)
			require(length == 160, "open")
			plain = out[:length]
		}
		require(bytes.Equal(plain, d.plain[i]) && decode(d.sink, plain) == d.control[i], "recovery")
		extra += len(wire) - len(plain)
		i++
	}
	require(extra == map[string]int{"clear": 0, "liveKit": 1650, "sframe": 982}[profile], "size")
	first := delays[0]
	sort.Ints(delays)
	fmt.Printf("DELIVERY slot=%d frames=55 extra=%d excluded=%d firstUs=%d p50Us=%d p95Us=%d p99Us=%d\n",
		slot, extra, excluded, first, delays[27], delays[52], delays[54])
}
func connect(config *input, slot int, expected livekit.Encryption_Type, remote *direction) *lksdk.Room {
	cb := lksdk.NewRoomCallback()
	cb.OnTrackSubscribed = func(t *webrtc.TrackRemote, pub *lksdk.RemoteTrackPublication, p *lksdk.RemoteParticipant) {
		require(p.Identity() == []string{"B", "A"}[slot] && pub.TrackInfo().GetEncryption() == expected &&
			pub.Source() == livekit.TrackSource_MICROPHONE && t.Codec().MimeType == webrtc.MimeTypeOpus, "publication")
		go func() {
			for {
				pkt, _, err := t.ReadRTP()
				if err != nil {
					return
				}
				if len(pkt.Payload) == 0 {
					continue
				}
				select {
				case remote.incoming <- packet{bytes.Clone(pkt.Payload), time.Now()}:
				default:
					require(false, "overflow")
				}
			}
		}()
	}
	url := fmt.Sprintf("ws://127.0.0.1:%d", config.Port)
	room, err := lksdk.ConnectToRoomWithToken(url, config.Tokens[slot], cb, lksdk.WithDisableRegionDiscovery(),
		lksdk.WithDisableTURN(), lksdk.WithConnectTimeout(6*time.Second))
	require(err == nil && room.LocalParticipant.Identity() == []string{"A", "B"}[slot], "join")
	return room
}
func main() {
	var in input
	require(json.NewDecoder(io.LimitReader(os.Stdin, 400000)).Decode(&in) == nil && in.Port > 1024, "input")
	kind, ok := map[string]livekit.Encryption_Type{"clear": livekit.Encryption_NONE,
		"liveKit": livekit.Encryption_GCM, "sframe": livekit.Encryption_CUSTOM}[in.Profile]
	require(ok, "profile")
	dirs := [2]*direction{prepare(in.Samples[0], in.Profile, 1), prepare(in.Samples[1], in.Profile, 2)}
	defer dirs[0].close()
	defer dirs[1].close()
	rooms := [2]*lksdk.Room{connect(&in, 0, kind, dirs[1]), connect(&in, 1, kind, dirs[0])}
	for i, d := range dirs {
		track, err := lksdk.NewLocalTrack(webrtc.RTPCodecCapability{MimeType: webrtc.MimeTypeOpus, ClockRate: 48000, Channels: 2})
		require(err == nil, "track")
		d.track = track
		_, err = rooms[i].LocalParticipant.PublishTrack(track, &lksdk.TrackPublicationOptions{
			Name: "synthetic", Source: livekit.TrackSource_MICROPHONE, DisableDTX: true, Encryption: kind})
		require(err == nil, "publish")
	}
	deadline := time.Now().Add(4 * time.Second)
	for !dirs[0].track.IsBound() || !dirs[1].track.IsBound() {
		require(time.Now().Before(deadline), "bind")
		time.Sleep(10 * time.Millisecond)
	}
	// Stabilize the two subscriptions. This is not an authenticated readiness barrier.
	start := time.Now().Add(time.Second)
	for i := range frames {
		time.Sleep(time.Until(start.Add(time.Duration(i) * interval)))
		for _, d := range dirs {
			pkt := rtp.Packet{Header: rtp.Header{Version: 2, Marker: i == 0, SequenceNumber: uint16(i + 1),
				Timestamp: uint32((i + 1) * 960)}, Payload: bytes.Clone(d.protected[i])}
			d.times[i] = time.Now()
			require(d.track.WriteRTP(&pkt, nil) == nil, "send")
		}
	}
	for i, d := range dirs {
		d.verify(in.Profile, i, rooms[1-i].SifTrailer())
	}
	time.Sleep(200 * time.Millisecond)
	require(len(dirs[0].incoming) == 0 && len(dirs[1].incoming) == 0, "extra")
	rooms[0].Disconnect()
	rooms[1].Disconnect()
	fmt.Println("FORWARD passed")
}
