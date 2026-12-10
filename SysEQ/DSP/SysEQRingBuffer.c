#include "SysEQRingBuffer.h"

#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#define SYSEQ_RB_MIN_CAPACITY 64u
#define SYSEQ_RB_MAX_CAPACITY (1u << 24)

struct SysEQRingBuffer {
    float *buffer_l;
    float *buffer_r;
    uint32_t capacity;
    uint32_t mask;
    _Atomic uint32_t write_pos;
    _Atomic uint32_t read_pos;
    _Atomic bool enabled;
};

static uint32_t next_power_of_two(uint32_t v) {
    if (v <= SYSEQ_RB_MIN_CAPACITY) return SYSEQ_RB_MIN_CAPACITY;
    if (v >= SYSEQ_RB_MAX_CAPACITY) return SYSEQ_RB_MAX_CAPACITY;
    v--;
    v |= v >> 1;
    v |= v >> 2;
    v |= v >> 4;
    v |= v >> 8;
    v |= v >> 16;
    return v + 1u;
}

SysEQRingBuffer *syseq_ringbuffer_create(uint32_t capacity) {
    SysEQRingBuffer *rb = (SysEQRingBuffer *)calloc(1, sizeof(SysEQRingBuffer));
    if (!rb) return NULL;

    const uint32_t pow2 = next_power_of_two(capacity);
    rb->buffer_l = (float *)calloc(pow2, sizeof(float));
    rb->buffer_r = (float *)calloc(pow2, sizeof(float));
    if (!rb->buffer_l || !rb->buffer_r) {
        free(rb->buffer_l);
        free(rb->buffer_r);
        free(rb);
        return NULL;
    }

    rb->capacity = pow2;
    rb->mask = pow2 - 1u;
    atomic_init(&rb->write_pos, 0u);
    atomic_init(&rb->read_pos, 0u);
    atomic_init(&rb->enabled, true);
    return rb;
}

void syseq_ringbuffer_set_enabled(SysEQRingBuffer *rb, bool enabled) {
    if (!rb) return;
    atomic_store_explicit(&rb->enabled, enabled, memory_order_release);
}

void syseq_ringbuffer_destroy(SysEQRingBuffer *rb) {
    if (!rb) return;
    free(rb->buffer_l);
    free(rb->buffer_r);
    free(rb);
}

void syseq_ringbuffer_reset(SysEQRingBuffer *rb) {
    if (!rb) return;
    // Consumer-only SPSC reset: advance read_pos to current write_pos.
    // Never write write_pos from the consumer thread to avoid racing the audio producer.
    const uint32_t w = atomic_load_explicit(&rb->write_pos, memory_order_acquire);
    atomic_store_explicit(&rb->read_pos, w, memory_order_release);
}

void syseq_ringbuffer_write_stereo(
    SysEQRingBuffer *rb,
    const float *left,
    const float *right,
    uint32_t frame_count
) {
    if (!rb || !left || !right || frame_count == 0) return;
    if (!atomic_load_explicit(&rb->enabled, memory_order_acquire)) return;

    const uint32_t w = atomic_load_explicit(&rb->write_pos, memory_order_relaxed);
    const uint32_t r = atomic_load_explicit(&rb->read_pos, memory_order_acquire);
    const uint32_t used = w - r;
    if (used >= rb->capacity) return;

    const uint32_t free_space = rb->capacity - used;

    // If UI falls behind, skip excess old frames cleanly rather than blocking or corrupting.
    const uint32_t to_write = frame_count <= free_space ? frame_count : free_space;
    if (to_write == 0) return;

    const uint32_t start_offset = frame_count - to_write;
    for (uint32_t i = 0; i < to_write; ++i) {
        const uint32_t src = start_offset + i;
        const uint32_t dst = (w + i) & rb->mask;
        rb->buffer_l[dst] = left[src];
        rb->buffer_r[dst] = right[src];
    }

    atomic_store_explicit(&rb->write_pos, w + to_write, memory_order_release);
}

uint32_t syseq_ringbuffer_read_stereo(
    SysEQRingBuffer *rb,
    float *out_left,
    float *out_right,
    uint32_t max_count
) {
    if (!rb || !out_left || !out_right || max_count == 0) return 0;

    const uint32_t w = atomic_load_explicit(&rb->write_pos, memory_order_acquire);
    const uint32_t r = atomic_load_explicit(&rb->read_pos, memory_order_relaxed);
    const uint32_t available = w - r;
    if (available == 0) return 0;

    const uint32_t clamped_available = available <= rb->capacity ? available : rb->capacity;
    const uint32_t to_read = clamped_available <= max_count ? clamped_available : max_count;
    // If more than max_count is buffered, advance to keep latency minimal and catch the newest frames.
    const uint32_t read_start = clamped_available > max_count ? (w - max_count) : (w - clamped_available);

    for (uint32_t i = 0; i < to_read; ++i) {
        const uint32_t src = (read_start + i) & rb->mask;
        out_left[i] = rb->buffer_l[src];
        out_right[i] = rb->buffer_r[src];
    }

    atomic_store_explicit(&rb->read_pos, w, memory_order_release);
    return to_read;
}

void syseq_ringbuffer_write_mono_mix(
    SysEQRingBuffer *rb,
    const float *left,
    const float *right,
    uint32_t frame_count
) {
    syseq_ringbuffer_write_stereo(rb, left, right, frame_count);
}

uint32_t syseq_ringbuffer_read(
    SysEQRingBuffer *rb,
    float *out_samples,
    uint32_t max_count
) {
    if (!rb || !out_samples || max_count == 0) return 0;

    const uint32_t w = atomic_load_explicit(&rb->write_pos, memory_order_acquire);
    const uint32_t r = atomic_load_explicit(&rb->read_pos, memory_order_relaxed);
    const uint32_t available = w - r;
    if (available == 0) return 0;

    const uint32_t clamped_available = available <= rb->capacity ? available : rb->capacity;
    const uint32_t to_read = clamped_available <= max_count ? clamped_available : max_count;
    const uint32_t read_start = clamped_available > max_count ? (w - max_count) : (w - clamped_available);

    for (uint32_t i = 0; i < to_read; ++i) {
        const uint32_t src = (read_start + i) & rb->mask;
        out_samples[i] = 0.5f * (rb->buffer_l[src] + rb->buffer_r[src]);
    }

    atomic_store_explicit(&rb->read_pos, w, memory_order_release);
    return to_read;
}
