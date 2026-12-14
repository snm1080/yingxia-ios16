// Caller-owned random-access media (e.g. one selected optical-disc title).
// The decoder's byte/seek/deadline budgets apply to this cursor exactly as to a URL.
#pragma once
#include "TVMedia.h"
#include <libavformat/avformat.h>
#include <libavutil/mem.h>
#include <errno.h>
#include <stdio.h>

typedef struct {
    const TVMByteSource *source;
    int64_t position, *remaining;
    int seeks, maxSeeks, error;
    AVIOInterruptCB interrupt;
} TVMByteIO;

static int tvm_byte_read(void *opaque, uint8_t *buffer, int size) {
    TVMByteIO *io = opaque;
    if (io->interrupt.callback(io->interrupt.opaque)) return io->error = AVERROR_EXIT;
    if (io->position == io->source->size) return AVERROR_EOF;
    if (*io->remaining <= 0) return io->error = AVERROR(ENOSPC);
    int wanted = (int)FFMIN(FFMIN(size, *io->remaining), io->source->size - io->position);
    int count = io->source->read(io->source->context, io->position, buffer, wanted);
    if (count < 0) return io->error = count;
    if (!count || count > wanted) return io->error = AVERROR(EIO);
    io->position += count;
    *io->remaining -= count;
    return count;
}

static int64_t tvm_byte_seek(void *opaque, int64_t offset, int whence) {
    TVMByteIO *io = opaque;
    if (io->interrupt.callback(io->interrupt.opaque)) return io->error = AVERROR_EXIT;
    whence &= ~AVSEEK_FORCE;
    if (whence == AVSEEK_SIZE) return io->source->size;
    if (++io->seeks > io->maxSeeks) return io->error = AVERROR(ENOSPC);
    int64_t base;
    switch (whence) {
        case SEEK_SET: base = 0; break;
        case SEEK_CUR: base = io->position; break;
        case SEEK_END: base = io->source->size; break;
        default: return AVERROR(EINVAL);
    }
    if (offset < -base || offset > io->source->size - base) return AVERROR(EINVAL);
    return io->position = base + offset;
}

static AVIOContext *tvm_byte_open(TVMByteIO *io) {
    const int capacity = 32768;
    uint8_t *buffer = av_malloc(capacity);
    if (!buffer) return NULL;
    AVIOContext *context = avio_alloc_context(buffer, capacity, 0, io, tvm_byte_read, NULL, tvm_byte_seek);
    if (!context) av_free(buffer);
    return context;
}

static void tvm_byte_close(AVIOContext **context) {
    if (!*context) return;
    av_freep(&(*context)->buffer);
    avio_context_free(context);
}
