#ifndef SysEQRingBuffer_h
#define SysEQRingBuffer_h

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct SysEQRingBuffer SysEQRingBuffer;

/// Creates a power-of-two capacity lock-free SPSC stereo ring buffer.
SysEQRingBuffer *syseq_ringbuffer_create(uint32_t capacity);

/// Destroys the ring buffer and frees memory.
void syseq_ringbuffer_destroy(SysEQRingBuffer *rb);

/// Consumer-safe reset: advances read position to current write position without racing the producer.
void syseq_ringbuffer_reset(SysEQRingBuffer *rb);

/// Enables or disables producer writes atomically (real-time safe).
void syseq_ringbuffer_set_enabled(SysEQRingBuffer *rb, bool enabled);

/// Real-time safe producer write: stores stereo L/R frames into the ring buffer.
void syseq_ringbuffer_write_stereo(
    SysEQRingBuffer *rb,
    const float *left,
    const float *right,
    uint32_t frame_count
);

/// Consumer read: reads up to `max_count` available stereo frames; returns number of frames read.
uint32_t syseq_ringbuffer_read_stereo(
    SysEQRingBuffer *rb,
    float *out_left,
    float *out_right,
    uint32_t max_count
);

/// Real-time safe producer write (legacy mono mix convenience wrapper).
void syseq_ringbuffer_write_mono_mix(
    SysEQRingBuffer *rb,
    const float *left,
    const float *right,
    uint32_t frame_count
);

/// Consumer read (legacy mono convenience wrapper): reads mono mix 0.5*(L+R) of up to `max_count` frames.
uint32_t syseq_ringbuffer_read(
    SysEQRingBuffer *rb,
    float *out_samples,
    uint32_t max_count
);

#ifdef __cplusplus
}
#endif

#endif /* SysEQRingBuffer_h */
