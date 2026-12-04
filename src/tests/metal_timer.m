#include "metal_tests.h"

#import <Metal/Metal.h>

#include <libplacebo/dispatch.h>
#include <libplacebo/renderer.h>
#include <libplacebo/shaders/custom.h>

enum { RECORDS = 16 };

static void draw(pl_dispatch dp, pl_tex target, pl_timer timer, pl_rect2d rect)
{
    pl_shader sh = pl_dispatch_begin(dp);
    REQUIRE(pl_shader_custom(sh, &(struct pl_custom_shader) {
        .body   = "color = vec4(fract(gl_FragCoord.xy / 71.0), 0.75, 1.0);",
        .input  = PL_SHADER_SIG_NONE,
        .output = PL_SHADER_SIG_COLOR,
    }));
    REQUIRE(pl_dispatch_finish(dp, pl_dispatch_params(
        .shader = &sh,
        .target = target,
        .timer  = timer,
        .rect   = rect,
    )));
}

static void transfer_tests(pl_gpu gpu, pl_timer timer, pl_tex target)
{
    uint8_t src[TEX_BYTES] = { 1, 2, 3, 4 };
    uint8_t dst[TEX_BYTES];
    REQUIRE(pl_tex_upload(gpu, pl_tex_transfer_params(
        .tex = target, .ptr = src, .timer = timer,
    )));
    pl_gpu_finish(gpu);
    REQUIRE(pl_timer_query(gpu, timer) > 0);
    REQUIRE(pl_timer_query(gpu, timer) == 0);

    REQUIRE(pl_tex_download(gpu, pl_tex_transfer_params(
        .tex = target, .ptr = dst, .timer = timer,
    )));
    pl_gpu_finish(gpu);
    REQUIRE(pl_timer_query(gpu, timer) > 0);
    REQUIRE(pl_timer_query(gpu, timer) == 0);
    REQUIRE_MEMEQ(dst, src, sizeof(src));
}

struct dispatch_observation {
    int calls, samples, traces;
    uint64_t signature, last;
};

static void observe_dispatch(void *priv, const struct pl_dispatch_info *info)
{
    struct dispatch_observation *obs = priv;
    if (obs->calls)
        REQUIRE_CMP(info->signature, ==, obs->signature, PRIu64);
    obs->calls++;
    obs->samples = info->num_samples;
    obs->signature = info->signature;
    obs->last = info->last;
}

static void observe_trace(void *priv, enum pl_log_level level, const char *msg)
{
    struct dispatch_observation *obs = priv;
    if (level == PL_LOG_TRACE && strstr(msg, " ms on shader: "))
        obs->traces++;
}

static void dispatch_tests(pl_gpu gpu, pl_timer timer, pl_tex target)
{
    struct dispatch_observation obs = {0};
    pl_log log = pl_log_create(PL_API_VER, pl_log_params(
        .log_cb = observe_trace, .log_priv = &obs, .log_level = PL_LOG_DEBUG,
    ));
    pl_dispatch dp = pl_dispatch_create(log, gpu);
    const pl_rect2d full = {0};

    for (int i = 0; i < 2; i++) {
        draw(dp, target, NULL, full);
        pl_gpu_finish(gpu);
    }

    pl_dispatch_callback(dp, &obs, observe_dispatch);
    draw(dp, target, NULL, full);
    REQUIRE_CMP(obs.calls, ==, 1, "d");
    REQUIRE_CMP(obs.samples, ==, 0, "d");
    pl_gpu_finish(gpu);
    draw(dp, target, NULL, full);
    REQUIRE_CMP(obs.samples, ==, 1, "d");
    REQUIRE(obs.last > 0);
    pl_gpu_finish(gpu);

    draw(dp, target, timer, full);
    REQUIRE_CMP(obs.samples, ==, 1, "d");
    pl_gpu_finish(gpu);
    REQUIRE(pl_timer_query(gpu, timer) > 0);
    REQUIRE(pl_timer_query(gpu, timer) == 0);

    pl_dispatch_callback(dp, NULL, NULL);
    draw(dp, target, NULL, full);
    pl_gpu_finish(gpu);
    draw(dp, target, timer, full);
    pl_gpu_finish(gpu);
    REQUIRE(pl_timer_query(gpu, timer) > 0);
    REQUIRE(pl_timer_query(gpu, timer) == 0);
    REQUIRE_CMP(obs.calls, ==, 3, "d");
    REQUIRE_CMP(obs.traces, ==, 0, "d");

    pl_dispatch_callback(dp, &obs, observe_dispatch);
    draw(dp, target, NULL, full);
    REQUIRE_CMP(obs.samples, ==, 2, "d");
    pl_gpu_finish(gpu);

    pl_dispatch_callback(dp, NULL, NULL);
    pl_log_level_update(log, PL_LOG_TRACE);
    draw(dp, target, NULL, full);
    REQUIRE_CMP(obs.traces, ==, 1, "d");
    pl_gpu_finish(gpu);
    draw(dp, target, NULL, full);
    REQUIRE_CMP(obs.traces, ==, 2, "d");
    pl_gpu_finish(gpu);

    pl_dispatch_destroy(&dp);
    pl_log_destroy(&log);
}

struct render_observation {
    int calls, samples;
};

static void observe_render(void *priv, const struct pl_render_info *info)
{
    struct render_observation *obs = priv;
    obs->calls++;
    obs->samples += info->pass->num_samples;
}

static void renderer_tests(pl_gpu gpu, pl_tex source)
{
    pl_renderer rr = pl_renderer_create(gpu->log, gpu);
    REQUIRE(rr);
    pl_tex dest = create_rgba8(gpu);
    const struct pl_frame image = {
        .num_planes = 1,
        .planes = {{
            .texture = source, .components = 4, .component_mapping = {0, 1, 2, 3},
        }},
        .repr = pl_color_repr_rgb,
        .color = pl_color_space_srgb,
    };
    struct pl_frame target = image;
    target.planes[0].texture = dest;
    target.color = pl_color_space_bt709;

    struct render_observation obs = {0};
    struct pl_render_params params = pl_render_fast_params;
    REQUIRE(pl_render_image(rr, &image, &target, &params));
    pl_gpu_finish(gpu);

    params.info_callback = observe_render;
    params.info_priv = &obs;
    REQUIRE(pl_render_image(rr, &image, &target, &params));
    REQUIRE_CMP(obs.calls, ==, 1, "d");
    REQUIRE_CMP(obs.samples, ==, 0, "d");
    pl_gpu_finish(gpu);

    params.info_callback = NULL;
    REQUIRE(pl_render_image(rr, &image, &target, &params));
    pl_gpu_finish(gpu);
    REQUIRE_CMP(obs.calls, ==, 1, "d");

    params.info_callback = observe_render;
    REQUIRE(pl_render_image(rr, &image, &target, &params));
    REQUIRE_CMP(obs.calls, ==, 2, "d");
    REQUIRE_CMP(obs.samples, ==, 1, "d");
    pl_gpu_finish(gpu);

    pl_renderer_destroy(&rr);
    pl_tex_destroy(gpu, &dest);
}

static uint64_t next_duration(pl_gpu gpu, pl_timer timer)
{
    uint64_t ns = pl_timer_query(gpu, timer);
    REQUIRE(ns > 0);
    return ns;
}

static void ring_tests(pl_metal mtl, pl_dispatch dp, pl_timer timer, pl_tex small)
{
    pl_gpu gpu = mtl->gpu;
    pl_tex large = pl_tex_create(gpu, pl_tex_params(
        .format = small->params.format, .w = 1024, .h = 1024, .renderable = true,
    ));
    REQUIRE(large);
    const pl_rect2d full = {0};

    draw(dp, small, timer, full);
    pl_gpu_flush(gpu);
    draw(dp, large, timer, full);
    pl_gpu_flush(gpu);
    draw(dp, small, timer, full);
    pl_gpu_finish(gpu);
    uint64_t first = next_duration(gpu, timer);
    uint64_t middle = next_duration(gpu, timer);
    uint64_t last = next_duration(gpu, timer);
    REQUIRE_CMP(middle, >, PL_MAX(first, last), PRIu64);
    REQUIRE(pl_timer_query(gpu, timer) == 0);

    draw(dp, large, timer, full);
    for (int i = 1; i < RECORDS; i++)
        draw(dp, small, timer, full);
    pl_gpu_finish(gpu);
    draw(dp, large, timer, full);
    pl_gpu_finish(gpu);

    uint64_t max_small = 0;
    for (int i = 1; i < RECORDS; i++) {
        uint64_t ns = next_duration(gpu, timer);
        max_small = PL_MAX(max_small, ns);
    }
    REQUIRE_CMP(next_duration(gpu, timer), >, max_small, PRIu64);
    REQUIRE(pl_timer_query(gpu, timer) == 0);

    pl_rect2d outside = { TEX_DIM, 0, TEX_DIM + 1, 1 };
    draw(dp, small, timer, outside);
    pl_gpu_finish(gpu);
    REQUIRE(pl_timer_query(gpu, timer) == 0);

    void *gate = gate_close(mtl);
    for (int i = 0; i < RECORDS; i++)
        draw(dp, i == 1 ? large : small, timer, full);
    draw(dp, large, timer, full);
    pl_gpu_flush(gpu);
    REQUIRE(pl_timer_query(gpu, timer) == 0);
    gate_open(gate);
    pl_gpu_finish(gpu);

    first = next_duration(gpu, timer);
    middle = next_duration(gpu, timer);
    REQUIRE_CMP(middle, >, first, PRIu64);
    for (int i = 2; i < RECORDS; i++)
        REQUIRE_CMP(next_duration(gpu, timer), <, middle, PRIu64);
    REQUIRE(pl_timer_query(gpu, timer) == 0);
    pl_tex_destroy(gpu, &large);
}

static void gate_tests(pl_metal mtl, pl_dispatch dp, pl_timer *timer, pl_tex target)
{
    pl_gpu gpu = mtl->gpu;
    const pl_rect2d full = {0};
    draw(dp, target, *timer, full);
    pl_gpu_finish(gpu);

    void *gate = gate_close(mtl);
    draw(dp, target, *timer, full);
    pl_gpu_flush(gpu);
    REQUIRE(pl_timer_query(gpu, *timer) > 0);
    REQUIRE(pl_timer_query(gpu, *timer) == 0);
    gate_open(gate);
    pl_gpu_finish(gpu);
    REQUIRE(pl_timer_query(gpu, *timer) > 0);
    REQUIRE(pl_timer_query(gpu, *timer) == 0);

    gate = gate_close(mtl);
    draw(dp, target, *timer, full);
    pl_gpu_flush(gpu);
    pl_timer_destroy(gpu, timer);
    REQUIRE(!*timer);
    REQUIRE(pl_tex_poll(gpu, target, 0));
    gate_open(gate);
    pl_gpu_finish(gpu);
}

static id<MTLCounterSet> device_timestamps(id<MTLDevice> device)
{
    if (![device supportsCounterSampling:MTLCounterSamplingPointAtStageBoundary])
        return nil;

    for (id<MTLCounterSet> set in device.counterSets) {
        if ([set.name isEqualToString:MTLCommonCounterSetTimestamp]) {
            for (id<MTLCounter> counter in set.counters) {
                if ([counter.name isEqualToString:MTLCommonCounterTimestamp])
                    return set;
            }
        }
    }
    return nil;
}

static void timestamp_units_test(pl_metal mtl, id<MTLCounterSet> timestamps)
{
    id<MTLDevice> device = (__bridge id<MTLDevice>) mtl->device;
    id<MTLCommandQueue> queue = (__bridge id<MTLCommandQueue>) mtl->queue;
    MTLCounterSampleBufferDescriptor *desc = [[MTLCounterSampleBufferDescriptor alloc] init];
    desc.counterSet = timestamps;
    desc.storageMode = MTLStorageModeShared;
    desc.sampleCount = 2;
    id<MTLCounterSampleBuffer> counter = [device newCounterSampleBufferWithDescriptor:desc
                                                                              error:nil];
    REQUIRE(counter);

    id<MTLBuffer> dst = [device newBufferWithLength:1 << 20 options:MTLResourceStorageModePrivate];
    REQUIRE(dst);
    id<MTLCommandBuffer> cmd = [queue commandBuffer];
    REQUIRE(cmd);
    MTLBlitPassDescriptor *blit = [MTLBlitPassDescriptor blitPassDescriptor];
    blit.sampleBufferAttachments[0].sampleBuffer = counter;
    blit.sampleBufferAttachments[0].startOfEncoderSampleIndex = 0;
    blit.sampleBufferAttachments[0].endOfEncoderSampleIndex = 1;
    id<MTLBlitCommandEncoder> enc = [cmd blitCommandEncoderWithDescriptor:blit];
    REQUIRE(enc);
    [enc fillBuffer:dst range:NSMakeRange(0, dst.length) value:0x61];
    [enc endEncoding];

    MTLTimestamp cpu_start, gpu_start, cpu_end, gpu_end;
    [device sampleTimestamps:&cpu_start gpuTimestamp:&gpu_start];
    [cmd commit];
    [cmd waitUntilCompleted];
    [device sampleTimestamps:&cpu_end gpuTimestamp:&gpu_end];
    REQUIRE(cmd.status == MTLCommandBufferStatusCompleted);
    REQUIRE(cpu_end > cpu_start && gpu_end > gpu_start);

    NSData *data = [counter resolveCounterRange:NSMakeRange(0, 2)];
    REQUIRE(data.length == 2 * sizeof(MTLCounterResultTimestamp));
    const MTLCounterResultTimestamp *samples = data.bytes;
    uint64_t start = samples[0].timestamp, end = samples[1].timestamp;
    REQUIRE_CMP(start, >=, gpu_start, PRIu64);
    REQUIRE_CMP(end, >, start, PRIu64);
    REQUIRE_CMP(end, <=, gpu_end, PRIu64);
    double ratio = (double) (cpu_end - cpu_start) / (gpu_end - gpu_start);
    REQUIRE_CMP(ratio, >, 0.99, "f");
    REQUIRE_CMP(ratio, <, 1.01, "f");
    printf("Metal timestamp counters: %.6f ns/tick, blit %"PRIu64" ticks\n",
           ratio, end - start);
}

static void compute_timer_tests(pl_metal mtl, pl_timer timer)
{
    pl_gpu gpu = mtl->gpu;
    const int groups = 1024;
    pl_buf result = pl_buf_create(gpu, pl_buf_params(
        .size = groups * 64 * sizeof(uint32_t), .storable = true,
    ));
    pl_pass pass = pl_pass_create(gpu, &(struct pl_pass_params) {
        .type = PL_PASS_COMPUTE,
        .glsl_shader = "#version 450\n"
            "layout(local_size_x=64) in;\n"
            "layout(std430, binding=0) writeonly buffer Result { uint data[]; };\n"
            "void main() { data[gl_GlobalInvocationID.x] = gl_LocalInvocationID.x; }\n",
        .descriptors = &(struct pl_desc) {
            .name = "Result", .type = PL_DESC_BUF_STORAGE, .access = PL_DESC_ACCESS_WRITEONLY,
        },
        .num_descriptors = 1,
    });
    REQUIRE(result && pass);
    struct pl_pass_run_params params = {
        .pass = pass, .compute_groups = { groups, 1, 1 }, .timer = timer,
        .desc_bindings = &(struct pl_desc_binding) { .object = result },
    };

    void *gate = gate_close(mtl);
    pl_pass_run(gpu, &params);
    pl_gpu_flush(gpu);
    REQUIRE(pl_timer_query(gpu, timer) == 0);
    REQUIRE(pl_buf_poll(gpu, result, 0));

    id<MTLDevice> device = (__bridge id<MTLDevice>) mtl->device;
    MTLTimestamp cpu_start, gpu_start, cpu_end, gpu_end;
    [device sampleTimestamps:&cpu_start gpuTimestamp:&gpu_start];
    gate_open(gate);
    pl_gpu_finish(gpu);
    [device sampleTimestamps:&cpu_end gpuTimestamp:&gpu_end];
    uint64_t duration = next_duration(gpu, timer);
    REQUIRE(cpu_end > cpu_start && gpu_end > gpu_start);
    REQUIRE_CMP(duration, <=, gpu_end - gpu_start, PRIu64);
    double ratio = (double) (cpu_end - cpu_start) / (gpu_end - gpu_start);
    REQUIRE_CMP(ratio, >, 0.99, "f");
    REQUIRE_CMP(ratio, <, 1.01, "f");
    printf("Metal compute timestamp counters: %.6f ns/tick, dispatch %"PRIu64" ns\n",
           ratio, duration);

    for (int i = 1; i < RECORDS; i++)
        pl_pass_run(gpu, &params);
    pl_gpu_finish(gpu);
    for (int i = 1; i < RECORDS; i++)
        next_duration(gpu, timer);
    REQUIRE(pl_timer_query(gpu, timer) == 0);

    gate = gate_close(mtl);
    for (int i = 0; i < PL_ARRAY_SIZE(params.compute_groups); i++) {
        int count = params.compute_groups[i];
        params.compute_groups[i] = 0;
        pl_pass_run(gpu, &params);
        params.compute_groups[i] = count;
    }
    REQUIRE(!pl_buf_poll(gpu, result, 0));
    gate_open(gate);
    pl_gpu_finish(gpu);
    REQUIRE(pl_timer_query(gpu, timer) == 0);

    pl_pass_destroy(gpu, &pass);
    pl_buf_destroy(gpu, &result);
}

void metal_timer_tests(pl_metal mtl)
{
    @autoreleasepool {
        pl_gpu gpu = mtl->gpu;
        id<MTLCounterSet> timestamps = device_timestamps((__bridge id<MTLDevice>) mtl->device);
        pl_timer timer = pl_timer_create(gpu);
        REQUIRE(!!timer == !!timestamps);
        if (!timer)
            return;

        timestamp_units_test(mtl, timestamps);
        compute_timer_tests(mtl, timer);
        pl_tex target = create_rgba8(gpu);
        pl_dispatch dp = pl_dispatch_create(gpu->log, gpu);

        draw(dp, target, timer, (pl_rect2d) {0});
        pl_gpu_finish(gpu);
        REQUIRE(pl_timer_query(gpu, timer) > 0);
        REQUIRE(pl_timer_query(gpu, timer) == 0);

        transfer_tests(gpu, timer, target);
        dispatch_tests(gpu, timer, target);
        renderer_tests(gpu, target);
        ring_tests(mtl, dp, timer, target);
        gate_tests(mtl, dp, &timer, target);

        pl_dispatch_destroy(&dp);
        pl_tex_destroy(gpu, &target);
    }
}
