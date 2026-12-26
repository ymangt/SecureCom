// Hostless test processes only. All buffers remain owned by their callers.
#pragma once
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
typedef struct FramePair FramePair;
FramePair *frame_create(int sframe, const uint8_t *key32, uint64_t kid);
void frame_free(FramePair *);
int frame_seal(FramePair *, const uint8_t *, int size, uint32_t ssrc, uint32_t timestamp, uint8_t *out, int capacity);
int frame_open(FramePair *, const uint8_t *, int size, uint8_t *out, int capacity);
int frame_vector(void);
#ifndef SC_GCM_REFERENCE
typedef struct AudioCodec AudioCodec;
AudioCodec *audio_create(void);
void audio_free(AudioCodec *);
int audio_delay(AudioCodec *);
int audio_encode(AudioCodec *, const int16_t *in960, uint8_t *out, int capacity);
int audio_decode(AudioCodec *, const uint8_t *in, int size, int16_t *out960);
#endif
#ifdef __cplusplus
}
#endif
