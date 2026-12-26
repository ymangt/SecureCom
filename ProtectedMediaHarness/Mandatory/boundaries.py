"""Build-time overlay for one isolated audio-only process per participant."""
from pathlib import Path
import sys

root = Path(sys.argv[1])
def change(name, old, new):
    path = root/name
    text = path.read_text()
    if text.count(old) != 1:
        raise ValueError(name + " has drifted")
    path.write_text(text.replace(old, new))

# Object-file debug records must refer to the same relative paths in
# independently located checkouts. Preserve the UUID and debug records.
tag = '          "-all_load",\n          "-install_name",'
change("sdk/BUILD.gn", tag, """          "-all_load",
          "-Wl,-oso_prefix," + rebase_path(root_build_dir) + "/",
          "-install_name",""")

header = Path(__file__).with_name("QueueScope.hpp").read_text()
(root/"api/sc_fixture.h").write_text(header)
sender = "sdk/objc/api/peerconnection/RTCRtpSender.mm"
for name in [sender, "pc/srtp_transport.cc", "pc/channel.cc", "media/base/media_channel_impl.cc", "audio/channel_receive.cc", "audio/channel_send.cc", "audio/audio_transport_impl.cc"]:
    path = root/name
    text = path.read_text()
    if "sc_fixture" in text:
        raise ValueError(name + " is already patched")
    path.write_text('#include "api/sc_fixture.h"\n' + text)
change(sender, "@synthesize dtmfSender = _dtmfSender;", """@synthesize dtmfSender = _dtmfSender;
+ (void)scSetAudioFixture:(sc_fixture::Check)check invoke:(sc_fixture::Invoke)invoke generation:(uint64_t)generation {
  sc_fixture::invoke.store(invoke);
  sc_fixture::callback.store(check);
  sc_fixture::generation.store(generation);
}""")
for name, tag in [
    ("pc/channel.cc", '  TRACE_EVENT0("webrtc", "BaseChannel::SendPacket");'),
    ("audio/channel_receive.cc", "  const uint8_t* payload = packet + header.headerLength;"),
    ("audio/channel_send.cc", "  std::optional<uint8_t> audio_level_dbov;"),
    ("audio/audio_transport_impl.cc", '  RTC_DCHECK(audio_data);'),
    ("audio/audio_transport_impl.cc", '  TRACE_EVENT0("webrtc", "AudioTransportImpl::NeedMorePlayData");'),
    ("audio/audio_transport_impl.cc", '  TRACE_EVENT2("webrtc", "AudioTransportImpl::PullRenderData", "sample_rate",'),
]:
    change(name,tag,"  sc_fixture::Scope fixture_scope;\n"+tag)
change("pc/channel.cc", """  return rtcp ? rtp_transport_->SendRtcpPacket(packet, options, PF_SRTP_BYPASS)
              : rtp_transport_->SendRtpPacket(packet, options, PF_SRTP_BYPASS);""",
       """  if (rtcp) return rtp_transport_->SendRtcpPacket(packet, options, PF_SRTP_BYPASS);
  // Network thread after pacing, including retransmissions.
  RtpPacketReceived parsed;
  if (!srtp_active() || !parsed.Parse(*packet)) return false;
  sc_fixture::Hold<4>(1, parsed.payload().data(), parsed.payload().size(), parsed.Ssrc());
  auto* const transport = rtp_transport_;
  return sc_fixture::Perform(1, parsed.payload().data(), parsed.payload().size(),
                              parsed.Ssrc(), [&] {
    return transport->SendRtpPacket(packet, options, PF_SRTP_BYPASS);
  });""")
receive = "audio/channel_receive.cc"
tag = "  mutable Mutex neteq_mutex_;"
change(receive,tag,tag+"""
  uint64_t fixture_owner_ RTC_GUARDED_BY(neteq_mutex_) = 0;""")
change(receive,"""  if (neteq_->InsertPacket(header, payload,
                           RtpPacketInfo(header, receive_time)) != NetEq::kOK) {""",
       """  if (fixture_owner_ && fixture_owner_ != sc_fixture::active) {
    sc_fixture::Allowed(11);
    return;
  }
  sc_fixture::Hold<5>(2, payload.data(), payload.size(), header.ssrc);
  auto* const target = neteq_.get();
  bool inserted = false;
  const bool accepted = sc_fixture::Perform(2, payload.data(), payload.size(), header.ssrc, [&] {
    inserted = target->InsertPacket(header, payload, RtpPacketInfo(header, receive_time)) == NetEq::kOK;
    return inserted;
  });
  // Even a late successful insertion owns the buffer until destruction.
  if (inserted) fixture_owner_ = sc_fixture::active;
  if (!accepted) {""")
tag = "    if (neteq_->GetAudio(audio_frame) != NetEq::kOK) {"
change(receive,tag,"""    sc_fixture::Scope ownership;
    if (fixture_owner_ && (fixture_owner_ != sc_fixture::active ||
                           !sc_fixture::Allowed(32))) {
      audio_frame->Mute();
      return AudioMixer::Source::AudioFrameInfo::kMuted;
    }
""" + tag)
for name, number in [("audio/channel_send.cc",9), ("audio/channel_receive.cc",10)]:
    tag = "} else if (crypto_options_.sframe.require_frame_encryption) {"
    notice = "sc_fixture::Allowed(9);" if number == 9 else "if (payload_data_length) sc_fixture::Allowed(10);"
    change(name,tag,tag+"\n      "+notice)
tag = "  if (!payload.empty()) {"
change("audio/channel_send.cc",tag,"""  sc_fixture::Scope fixture_scope;
  if (!crypto_options_.sframe.require_frame_encryption) return -1;
  sc_fixture::Hold<2>(5, payload.data(), payload.size(), rtp_timestamp_without_offset);
""" + tag)
tag = "  const uint8_t* payload = packet + header.headerLength;"
change("audio/channel_receive.cc",tag,"""  if (!crypto_options_.sframe.require_frame_encryption || frame_transformer_delegate_) {
    sc_fixture::Allowed(11);
    return;
  }
""" + tag)
tag = "  if (async_audio_processing_)\n    async_audio_processing_->Process(std::move(audio_frame));\n  else\n    SendProcessedData(std::move(audio_frame));"
change("audio/audio_transport_impl.cc",tag,"""  if (async_audio_processing_) return -1;
  SendProcessedData(std::move(audio_frame));""")
change('audio/audio_transport_impl.cc', '  auto it = audio_senders_.begin();', """  if (audio_senders_.size() != 1) return;
  if (!sc_fixture::Allowed(3)) {
    audio_frame->Mute();
  } else {
    const auto* samples = reinterpret_cast<const uint8_t*>(audio_frame->data());
    const size_t n = audio_frame->samples_per_channel() * audio_frame->num_channels() * sizeof(int16_t);
    sc_fixture::Hold<0>(3, samples, n);
    if (!sc_fixture::Allowed(12, samples, n, audio_frame->num_channels())) audio_frame->Mute();
  }
  auto it = audio_senders_.begin();""")
tag = "  nSamplesOut = resampled.size();"
change('audio/audio_transport_impl.cc',tag,"""  if (!sc_fixture::Allowed(4)) {
    std::fill_n(static_cast<int16_t*>(audioSamples), nSamples * nChannels, int16_t{0});
    sc_fixture::Allowed(6, static_cast<const uint8_t*>(audioSamples),
                        nSamples * nChannels * sizeof(int16_t));
  } else {
    const size_t n = nSamples * nChannels * sizeof(int16_t);
    sc_fixture::Hold<6>(4, audioSamples, n);
    if (!sc_fixture::Allowed(13, static_cast<const uint8_t*>(audioSamples), n, nChannels)) {
      std::fill_n(static_cast<int16_t*>(audioSamples), nSamples * nChannels, int16_t{0});
      sc_fixture::Allowed(33, static_cast<const uint8_t*>(audioSamples), n);
    }
  }
""" + tag)
tag = "                                    number_of_frames, number_of_channels));"
change('audio/audio_transport_impl.cc',tag,tag+"""
  if (!sc_fixture::Allowed(4)) {
    std::fill_n(static_cast<int16_t*>(audio_data), number_of_frames * number_of_channels, int16_t{0});
    sc_fixture::Allowed(6, static_cast<const uint8_t*>(audio_data),
                        number_of_frames * number_of_channels * sizeof(int16_t));
  }""")
tag = "  std::optional<uint8_t> audio_level_dbov;"
change('audio/channel_send.cc',tag,"""  if (frame_transformer_delegate_) return -1;
  if (payloadSize > 0 &&
      (encoder_format_.name != "opus" ||
       !sc_fixture::Allowed(5, payloadData, payloadSize, rtp_timestamp + rtp_rtcp_->StartTimestamp()))) {
    return -1;
  }
  sc_fixture::Hold<1>(5, payloadData, payloadSize, rtp_timestamp);
""" + tag)

# One disposable subscriber. Hold an owned datagram, never a borrowed span.
# Both the following packet and the delayed original take the normal SRTP path.
transport = "pc/srtp_transport.cc"
tag = "  int decryption_failure_count_ = 0;"
change("pc/srtp_transport.h", tag, tag+"""
  struct FixtureDelayed {
    CopyOnWriteBuffer data;
    uint64_t generation;
    Timestamp arrival;
    EcnMarking ecn;
  };
  std::optional<FixtureDelayed> fixture_delayed_;""")
tag = "  if (!ProtectRtcp(*packet)) {"
change(transport, tag, """  sc_fixture::Scope rtcp_generation;
  sc_fixture::Allowed(41, packet->data(), packet->size());
""" + tag)
change(transport, """  CopyOnWriteBuffer payload(packet.payload());
  if (!UnprotectRtp(payload)) {""", """  sc_fixture::Scope ingress;
  const auto bytes = packet.payload();
  if (bytes.size() < 12) return;
  const auto arrival = packet.arrival_time().value_or(Timestamp::MinusInfinity());
  if (sc_fixture::Allowed(40, bytes.data(), 12)) return;
  if (sc_fixture::Allowed(43, bytes.data(), 12)) {
    if (fixture_delayed_) {
      sc_fixture::Allowed(11);
      return;
    }
    fixture_delayed_.emplace(FixtureDelayed{CopyOnWriteBuffer(bytes),
        sc_fixture::active, arrival, packet.ecn()});
    return;
  }
  auto deliver = [this](CopyOnWriteBuffer payload, Timestamp time, EcnMarking ecn) {
  if (!UnprotectRtp(payload)) {""")
change(transport, """  DemuxPacket(std::move(payload),
              packet.arrival_time().value_or(Timestamp::MinusInfinity()),
              packet.ecn());""", """  DemuxPacket(std::move(payload), time, ecn);
  };
  deliver(CopyOnWriteBuffer(bytes), arrival, packet.ecn());
  if (fixture_delayed_ && sc_fixture::Allowed(44, bytes.data(), 12)) {
    auto delayed = std::move(*fixture_delayed_);
    fixture_delayed_.reset();
    sc_fixture::Scope original(sc_fixture::Ticket{delayed.generation});
    if (original.current())
      deliver(std::move(delayed.data), delayed.arrival, delayed.ecn);
  }""")
# Pin a generation across the encoder, worker and final network thread hops.
# The pacer also retains packets independently. The post-pacer ledger checks
# every packet against the exact ciphertext of the current sender.
change("audio/channel_send.cc",
       "[this, post_task_time, audio_frame = std::move(audio_frame)]() mutable {",
       "sc_fixture::Queued<1>([this, post_task_time, audio_frame = std::move(audio_frame)]() mutable {")
tag = "TimeDelta::Millis(10));\n      });\n}\n\nANAStats ChannelSend"
change("audio/channel_send.cc",tag,tag.replace("});","}));"))
change("audio/channel_send.cc",
       "[this, frameType, payloadType, rtp_timestamp,",
       "sc_fixture::Queued<2>([this, frameType, payloadType, rtp_timestamp,")
tag = "absolute_capture_timestamp_ms, csrcs, audio_level_dbov);\n      }));"
change("audio/channel_send.cc",tag,tag.replace("}));","})));"))
change("media/base/media_channel_impl.cc",
       """auto send = [this, packet = CopyOnWriteBuffer(packet, kMaxRtpPacketLen),
               options]() mutable {
    DoSendPacket(&packet, false, TranslatePacketOptions(options));
  };""",
       """auto send = sc_fixture::Queued<3>([this, packet = CopyOnWriteBuffer(packet, kMaxRtpPacketLen),
               options]() mutable {
    sc_fixture::Hold<3>(1, packet.data(), packet.size());
    DoSendPacket(&packet, false, TranslatePacketOptions(options));
  });""")

tag = "  size_t payload_data_length = payload_length - header.paddingLength;"
change("audio/channel_receive.cc",tag,tag+"""
  const auto codec = payload_type_map_.find(header.payloadType);
  if (payload_data_length && (codec == payload_type_map_.end() ||
      codec->second.name != "opus" || codec->second.clockrate_hz != 48000)) {
    sc_fixture::Allowed(11);
    return;
  }
  if (payload_data_length && sc_fixture::Allowed(15, payload, payload_data_length, header.sequenceNumber)) return;""")
tag = "  resampler_helper_.MaybeResample(sample_rate_hz, audio_frame);"
change("audio/channel_receive.cc",tag,"""  {
    sc_fixture::Scope report;
    MutexLock lock(&neteq_mutex_);
    const auto stats = neteq_->GetLifetimeStatistics();
    const uint64_t sample[] = {stats.concealed_samples, stats.concealment_events,
        stats.jitter_buffer_delay_ms, stats.jitter_buffer_emitted_count,
        static_cast<uint64_t>(stats.interruption_count),
        static_cast<uint64_t>(stats.total_interruption_duration_ms)};
    sc_fixture::Allowed(14, reinterpret_cast<const uint8_t*>(sample), sizeof(sample));
  }
""" + tag)
