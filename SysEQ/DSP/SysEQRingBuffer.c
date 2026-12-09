#include "SysEQRingBuffer.h"

#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

struct SysEQRingBuffer {
    float *buffer;
    uint32_t capacity;
    uint32_t mask;
    _Atomic uint32_t write_pos;
    _Atomic uint32_t read_pos;
    _Atomic bool enabled;
};

static uint32_t next_power_of_two(uint32_t v) {
    if (v < 64u) return 64u;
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
    rb->buffer = (float *)calloc(pow2, sizeof(float));
    if (!rb->buffer) {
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
    free(rb->buffer);
    free(rb);
}

void syseq_ringbuffer_reset(SysEQRingBuffer *rb) {
    if (!rb) return;
    atomic_store_explicit(&rb->read_pos, 0u, memory_order_release);
    atomic_store_explicit(&rb->write_pos, 0u, memory_order_release);
}

void syseq_ringbuffer_write_mono_mix(
    SysEQRingBuffer *rb,
    const float *left,
    const float *right,
    uint32_t frame_count
) {
    if (!rb || !left || !right || frame_count == 0) return;
    if (!atomic_load_explicit(&rb->enabled, memory_order_acquire)) return;

    const uint32_t w = atomic_load_explicit(&rb->write_pos, memory_order_relaxed);
    const uint32_t r = atomic_load_explicit(&rb->read_pos, memory_order_acquire);
    const uint32_t free_space = rb->capacity - (w - r);

    // If UI falls behind, skip excess old frames cleanly rather than blocking or corrupting.
    const uint32_t to_write = frame_count <= free_space ? frame_count : free_space;
    if (to_write == 0) return;

    const uint32_t start_offset = frame_count - to_write;
    for (uint32_t i = 0; i < to_write; ++i) {
        const uint32_t src = start_offset + i;
        rb->buffer[(w + i) & rb->mask] = 0.5f * (left[src] + right[src]);
    }

    atomic_store_explicit(&rb->write_pos, w + to_write, memory_order_release);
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

    const uint32_t to_read = available <= max_count ? available : max_count;
    // If more than max_count is buffered, advance to keep latency minimal and catch the newest frames.
    const uint32_t read_start = available > max_count ? (w - max_count) : r;

    for (uint32_t i = 0; i < to_read; ++i) {
        out_samples[i] = rb->buffer[(read_start + i) & rb->mask];
    }

    atomic_store_explicit(&rb->read_pos, w, memory_order_release);
    return to_read;
}
