/*
 * This file is part of libplacebo.
 *
 * libplacebo is free software; you can redistribute it and/or
 * modify it under the terms of the GNU Lesser General Public
 * License as published by the Free Software Foundation; either
 * version 2.1 of the License, or (at your option) any later version.
 *
 * libplacebo is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU Lesser General Public License for more details.
 *
 * You should have received a copy of the GNU Lesser General Public
 * License along with libplacebo. If not, see <http://www.gnu.org/licenses/>.
 */

#include "gpu.h"

#define TIMER_RECORDS 16

struct timer_record {
    uint64_t seq;
    enum metal_timer_samples samples;
};

struct pl_timer_t {
    id<MTLCounterSampleBuffer> buffer;
    struct timer_record records[TIMER_RECORDS];
    unsigned first;
    unsigned num_records;
};

static id<MTLCounterSet> timestamp_set(id<MTLDevice> device)
{
    if (![device supportsCounterSampling:MTLCounterSamplingPointAtStageBoundary])
        return nil;

    for (id<MTLCounterSet> set in device.counterSets) {
        if (![set.name isEqualToString:MTLCommonCounterSetTimestamp])
            continue;
        for (id<MTLCounter> counter in set.counters) {
            if ([counter.name isEqualToString:MTLCommonCounterTimestamp])
                return set;
        }
    }

    return nil;
}

pl_timer metal_timer_create(pl_gpu gpu)
{
    @autoreleasepool {
        if (!metal_gpu_usable(gpu))
            return NULL;

        struct pl_mtl *p = PL_PRIV(gpu);
        id<MTLCounterSet> set = timestamp_set(p->device);
        if (!set)
            return NULL;

        MTLCounterSampleBufferDescriptor *desc = [[MTLCounterSampleBufferDescriptor alloc] init];
        desc.counterSet = set;
        desc.storageMode = MTLStorageModeShared;
        desc.sampleCount = TIMER_RECORDS * METAL_TIMER_RENDER;

        NSError *error = nil;
        id<MTLCounterSampleBuffer> buffer = [p->device newCounterSampleBufferWithDescriptor:desc
                                                                                     error:&error];
        if (!buffer) {
            PL_ERR(gpu, "Metal: failed creating timestamp sample buffer: %s",
                   error ? error.localizedDescription.UTF8String : "no error");
            return NULL;
        }

        pl_timer timer = pl_zalloc_ptr(NULL, timer);
        timer->buffer = buffer;
        return timer;
    }
}

void metal_timer_destroy(pl_gpu gpu, pl_timer timer)
{
    @autoreleasepool {
        timer->buffer = nil;
        pl_free(timer);
    }
}

struct metal_timer_sample metal_timer_begin(pl_gpu gpu, pl_timer timer)
{
    if (!timer)
        return (struct metal_timer_sample) {0};

    struct pl_mtl *p = PL_PRIV(gpu);
    unsigned slot = (timer->first + timer->num_records) % TIMER_RECORDS;
    if (timer->num_records == TIMER_RECORDS &&
        timer->records[slot].seq > atomic_load(&p->completed_seq))
    {
        return (struct metal_timer_sample) {0};
    }

    return (struct metal_timer_sample) {
        .buffer = timer->buffer,
        .index = slot * METAL_TIMER_RENDER,
    };
}

void metal_timer_end(struct metal_cmd *cmd, pl_timer timer,
                     struct metal_timer_sample sample, enum metal_timer_samples count)
{
    unsigned slot = sample.index / METAL_TIMER_RENDER;
    if (timer->num_records == TIMER_RECORDS) {
        timer->first = (timer->first + 1) % TIMER_RECORDS;
    } else {
        timer->num_records++;
    }

    timer->records[slot] = (struct timer_record) { .seq = cmd->seq, .samples = count };
    metal_cmd_retain(cmd, sample.buffer);
}

static uint64_t resolve_record(id<MTLCounterSampleBuffer> buffer, NSRange range)
{
    NSData *data = [buffer resolveCounterRange:range];
    if (data.length != range.length * sizeof(MTLCounterResultTimestamp))
        return 0;

    const MTLCounterResultTimestamp *samples = data.bytes;
    uint64_t duration = 0;
    for (NSUInteger i = 0; i < range.length; i += 2) {
        uint64_t start = samples[i].timestamp;
        uint64_t end = samples[i + 1].timestamp;
        if (!start || !end || start == MTLCounterErrorValue ||
            end == MTLCounterErrorValue || end < start)
            return 0;
        duration += end - start;
    }
    return duration;
}

uint64_t metal_timer_query(pl_gpu gpu, pl_timer timer)
{
    @autoreleasepool {
        struct pl_mtl *p = PL_PRIV(gpu);
        uint64_t completed = atomic_load(&p->completed_seq);
        while (timer->num_records) {
            unsigned slot = timer->first;
            struct timer_record record = timer->records[slot];
            if (record.seq > completed)
                break;

            timer->first = (slot + 1) % TIMER_RECORDS;
            timer->num_records--;
            uint64_t duration = resolve_record(timer->buffer,
                NSMakeRange(slot * METAL_TIMER_RENDER, record.samples));
            if (duration)
                return duration;
        }
        return 0;
    }
}
