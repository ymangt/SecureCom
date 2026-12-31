// Built by the pinned WebRTC toolchain in a separate simulator-only test.
// Keep Chromium C++ containers and allocation on this side of the test.
#include <TargetConditionals.h>
#if !TARGET_OS_SIMULATOR
#error "The packet codec fixture requires the simulator."
#endif
#include "modules/rtp_rtcp/source/rtp_packet.h"
#include <cstring>

extern "C" size_t sc_test_pack(uint8_t* out, size_t capacity, const uint8_t* media,
                               size_t length, uint32_t ssrc, uint32_t time,
                               uint16_t sequence) {
  webrtc::RtpPacket packet;
  if (length > packet.MaxPayloadSize()) return 0;
  packet.SetPayloadType(111);
  packet.SetSsrc(ssrc);
  packet.SetTimestamp(time);
  packet.SetSequenceNumber(sequence);
  packet.SetPayload({media, length});
  if (packet.size() > capacity) return 0;
  std::memcpy(out, packet.data(), packet.size());
  return packet.size();
}

extern "C" size_t sc_test_parse(uint8_t* out, size_t capacity, const uint8_t* data,
                                size_t size, uint32_t ssrc, uint32_t time,
                                uint16_t sequence) {
  webrtc::RtpPacket packet;
  if (!packet.Parse(data, size) || packet.PayloadType()!=111 || packet.Ssrc()!=ssrc ||
      packet.Timestamp()!=time || packet.SequenceNumber()!=sequence ||
      packet.payload().size() > capacity) return 0;
  std::memcpy(out, packet.payload().data(), packet.payload().size());
  return packet.payload().size();
}
