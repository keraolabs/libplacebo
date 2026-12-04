#include "metal_tests.h"

#include <libplacebo/renderer.h>
#include <libplacebo/shaders/custom.h>

#include <sys/mman.h>
#include <unistd.h>

static void compute_dispatch_test(pl_gpu gpu)
{
    pl_pass pass = pl_pass_create(gpu, &(struct pl_pass_params) {
        .type = PL_PASS_COMPUTE,
        .glsl_shader = "#version 450\n"
            "layout(local_size_x=8, local_size_y=4, local_size_z=2) in;\n"
            "layout(std430, binding=0) writeonly buffer Result { uint value[64]; };\n"
            "void main() {\n"
            "    uvec3 pos = gl_LocalInvocationID;\n"
            "    value[pos.x + 8u * pos.y + 32u * pos.z] = gl_LocalInvocationIndex + 1u;\n"
            "}\n",
        .descriptors = &(struct pl_desc) {
            .name = "Result", .type = PL_DESC_BUF_STORAGE,
            .access = PL_DESC_ACCESS_WRITEONLY,
        },
        .num_descriptors = 1,
    });
    REQUIRE(pass);
    uint32_t values[64] = {0};
    pl_buf result = pl_buf_create(gpu, pl_buf_params(
        .size = sizeof(values), .storable = true, .host_readable = true,
        .initial_data = values,
    ));
    REQUIRE(result);
    pl_pass_run(gpu, &(struct pl_pass_run_params) {
        .pass = pass, .compute_groups = {1, 1, 1},
        .desc_bindings = &(struct pl_desc_binding) { .object = result },
    });
    REQUIRE(pl_buf_read(gpu, result, 0, values, sizeof(values)));
    for (int i = 0; i < PL_ARRAY_SIZE(values); i++)
        REQUIRE_CMP(values[i], ==, (uint32_t) i + 1, PRIu32);
    pl_buf_destroy(gpu, &result);
    pl_pass_destroy(gpu, &pass);
}

static void run_uniform_read(pl_gpu gpu, pl_pass pass, pl_buf uniform,
                             pl_buf result, uint32_t *addend)
{
    pl_pass_run(gpu, &(struct pl_pass_run_params) {
        .pass = pass, .compute_groups = {1, 1, 1}, .push_constants = addend,
        .desc_bindings = (struct pl_desc_binding[]) {
            { .object = uniform }, { .object = result },
        },
    });
}

static void require_results(pl_gpu gpu, const pl_buf results[2],
                            const uint32_t expected[2])
{
    for (int i = 0; i < 2; i++) {
        uint32_t value = 0;
        REQUIRE(pl_buf_read(gpu, results[i], 0, &value, sizeof(value)));
        REQUIRE_CMP(value, ==, expected[i], PRIu32);
    }
}

static void uniform_buffer_tests(pl_metal mtl)
{
    pl_gpu gpu = mtl->gpu;
    pl_pass read = pl_pass_create(gpu, &(struct pl_pass_params) {
        .type = PL_PASS_COMPUTE,
        .glsl_shader = "#version 450\n"
            "layout(local_size_x=1) in;\n"
            "layout(std140, binding=0) uniform Input { uvec4 pad; uint value; };\n"
            "layout(std430, binding=1) writeonly buffer Result { uint result; };\n"
            "layout(push_constant) uniform Push { uint addend; };\n"
            "void main() { result = value + addend; }\n",
        .descriptors = (struct pl_desc[]) {
            { .name = "Input", .type = PL_DESC_BUF_UNIFORM },
            { .name = "Result", .type = PL_DESC_BUF_STORAGE, .binding = 1,
              .access = PL_DESC_ACCESS_WRITEONLY },
        },
        .num_descriptors = 2, .push_constants_size = sizeof(uint32_t),
    });
    pl_pass write = pl_pass_create(gpu, &(struct pl_pass_params) {
        .type = PL_PASS_COMPUTE,
        .glsl_shader = "#version 450\n"
            "layout(local_size_x=1) in;\n"
            "layout(std430, binding=0) writeonly buffer Input { uvec4 pad; uint value; };\n"
            "layout(push_constant) uniform Push { uint next_value; };\n"
            "void main() { value = next_value; }\n",
        .descriptors = &(struct pl_desc) {
            .name = "Input", .type = PL_DESC_BUF_STORAGE, .access = PL_DESC_ACCESS_WRITEONLY,
        },
        .num_descriptors = 1, .push_constants_size = sizeof(uint32_t),
    });
    REQUIRE(read && write);

    const uint32_t initial[5] = {2, 3, 5, 7, 11};
    long page = sysconf(_SC_PAGESIZE);
    REQUIRE(page > 0);
    uint8_t *mapping = mmap(NULL, 2 * page, PROT_READ | PROT_WRITE,
                            MAP_PRIVATE | MAP_ANON, -1, 0);
    REQUIRE(mapping != MAP_FAILED);
    REQUIRE(mprotect(mapping + page, page, PROT_NONE) == 0);
    void *data = mapping + page - sizeof(initial);
    memcpy(data, initial, sizeof(initial));
    pl_buf uniform = pl_buf_create(gpu, pl_buf_params(
        .size = sizeof(initial), .uniform = true, .host_writable = true,
        .initial_data = data,
    ));
    pl_buf private_buf = pl_buf_create(gpu, pl_buf_params(
        .size = sizeof(initial), .storable = true, .initial_data = data,
    ));
    REQUIRE(uniform && private_buf);
    REQUIRE(munmap(mapping, 2 * page) == 0);
    REQUIRE_CMP(uniform->params.size, ==, sizeof(initial), "zu");
    REQUIRE_CMP(private_buf->params.size, ==, sizeof(initial), "zu");
    pl_buf copy = pl_buf_create(gpu, pl_buf_params(
        .size = sizeof(initial), .host_readable = true,
    ));
    REQUIRE(copy);
    uint32_t copied[5] = {0};
    pl_buf_copy(gpu, copy, 0, private_buf, 0, sizeof(initial));
    REQUIRE(pl_buf_read(gpu, copy, 0, copied, sizeof(copied)));
    REQUIRE_MEMEQ(copied, initial, sizeof(copied));
    pl_buf_destroy(gpu, &copy);
    pl_buf_destroy(gpu, &private_buf);

    pl_buf results[2];
    for (int i = 0; i < PL_ARRAY_SIZE(results); i++) {
        results[i] = pl_buf_create(gpu, pl_buf_params(
            .size = sizeof(uint32_t), .storable = true, .host_readable = true,
        ));
        REQUIRE(results[i]);
    }
    void *gate = gate_close(mtl);
    uint32_t addend = 13;
    run_uniform_read(gpu, read, uniform, results[0], &addend);
    pl_buf_write(gpu, uniform, 4 * sizeof(uint32_t), &(uint32_t) { 31 }, sizeof(uint32_t));
    addend = 17;
    run_uniform_read(gpu, read, uniform, results[1], &addend);
    pl_buf_destroy(gpu, &uniform);
    REQUIRE(pl_buf_poll(gpu, results[0], 0));
    REQUIRE(pl_buf_poll(gpu, results[1], 0));
    gate_open(gate);
    require_results(gpu, results, (uint32_t[]) {24, 48});

    uint32_t written[] = {0x11223344, 0x55667788};
    for (int split = 0; split < 2; split++) {
        pl_buf mixed = pl_buf_create(gpu, pl_buf_params(
            .size = sizeof(initial), .uniform = true, .storable = true,
            .initial_data = initial,
        ));
        REQUIRE(mixed);
        gate = gate_close(mtl);
        for (int i = 0; i < PL_ARRAY_SIZE(results); i++) {
            pl_pass_run(gpu, &(struct pl_pass_run_params) {
                .pass = write, .compute_groups = {1, 1, 1}, .push_constants = &written[i],
                .desc_bindings = &(struct pl_desc_binding) { .object = mixed },
            });
            if (split)
                pl_gpu_flush(gpu);
            run_uniform_read(gpu, read, mixed, results[i], &(uint32_t) {0});
            if (split)
                pl_gpu_flush(gpu);
        }
        pl_buf_destroy(gpu, &mixed);
        REQUIRE(pl_buf_poll(gpu, results[0], 0));
        REQUIRE(pl_buf_poll(gpu, results[1], 0));
        if (split) {
            pl_pass_destroy(gpu, &write);
            pl_pass_destroy(gpu, &read);
        }
        gate_open(gate);
        require_results(gpu, results, written);
    }

    for (int i = 0; i < PL_ARRAY_SIZE(results); i++)
        pl_buf_destroy(gpu, &results[i]);
}

static void storage_image_write_tests(pl_gpu gpu, pl_dispatch dp)
{
    const struct {
        const char *format;
        uint32_t raster, compute;
    } formats[] = {
        { "bgra8",   0xffffff00, 0xff0000ff },
        { "bgr10a2", 0xfffffc00, 0xc00003ff },
    };
    pl_tex target = pl_tex_create(gpu, pl_tex_params(
        .w = TEX_DIM, .h = TEX_DIM, .renderable = true,
        .format = pl_find_named_fmt(gpu, "rgba8"),
    ));
    REQUIRE(target);

    for (int i = 0; i < PL_ARRAY_SIZE(formats); i++) {
        uint32_t pixels[TEX_DIM * TEX_DIM] = {0};
        pl_tex storage = pl_tex_create(gpu, pl_tex_params(
            .w = TEX_DIM, .h = TEX_DIM, .storable = true, .host_readable = true,
            .format = pl_find_named_fmt(gpu, formats[i].format),
            .initial_data = pixels,
        ));
        REQUIRE(storage);
        const struct pl_shader_desc desc = {
            .desc = { .name = "dest", .type = PL_DESC_STORAGE_IMG,
                      .access = PL_DESC_ACCESS_WRITEONLY },
            .binding = { .object = storage },
        };

        pl_shader sh = pl_dispatch_begin(dp);
        REQUIRE(pl_shader_custom(sh, &(struct pl_custom_shader) {
            .body = "imageStore(dest, ivec2(gl_FragCoord.xy), vec4(1, 1, 0, 1));"
                    "color = vec4(1);",
            .output = PL_SHADER_SIG_COLOR, .descriptors = &desc, .num_descriptors = 1,
        }));
        REQUIRE(pl_dispatch_finish(dp, pl_dispatch_params(.shader = &sh, .target = target)));
        REQUIRE(pl_tex_download(gpu, pl_tex_transfer_params(.tex = storage, .ptr = pixels)));
        for (int p = 0; p < PL_ARRAY_SIZE(pixels); p++)
            REQUIRE_CMP(pixels[p], ==, formats[i].raster, PRIx32);

        sh = pl_dispatch_begin(dp);
        REQUIRE(pl_shader_custom(sh, &(struct pl_custom_shader) {
            .body = "imageStore(dest, ivec2(gl_GlobalInvocationID.xy), vec4(0, 0, 1, 1));",
            .compute = true, .compute_group_size = { 8, 8 },
            .descriptors = &desc, .num_descriptors = 1,
        }));
        REQUIRE(pl_dispatch_compute(dp, pl_dispatch_compute_params(
            .shader = &sh, .width = TEX_DIM, .height = TEX_DIM,
        )));
        REQUIRE(pl_tex_download(gpu, pl_tex_transfer_params(.tex = storage, .ptr = pixels)));
        for (int p = 0; p < PL_ARRAY_SIZE(pixels); p++)
            REQUIRE_CMP(pixels[p], ==, formats[i].compute, PRIx32);
        pl_tex_destroy(gpu, &storage);
    }
    pl_tex_destroy(gpu, &target);
}

static void storage_image_readwrite_test(pl_gpu gpu, pl_dispatch dp)
{
    pl_fmt fmt = pl_find_named_fmt(gpu, "r32f");
    REQUIRE(fmt);
    if (!(fmt->caps & PL_FMT_CAP_READWRITE))
        return;

    struct pl_tex_params params = {
        .w = 1, .h = 1, .format = fmt, .storable = true,
        .initial_data = &(float) { 1.25f },
    };
    pl_tex src = pl_tex_create(gpu, &params);
    params.host_readable = true;
    params.initial_data = &(float) { 2.5f };
    pl_tex dst = pl_tex_create(gpu, &params);
    REQUIRE(src && dst);

    pl_shader sh = pl_dispatch_begin(dp);
    REQUIRE(pl_shader_custom(sh, &(struct pl_custom_shader) {
        .body = "imageStore(dest, ivec2(0), imageLoad(src, ivec2(0)) + "
                "imageLoad(dest, ivec2(0)));",
        .compute = true, .compute_group_size = { 1, 1 }, .num_descriptors = 2,
        .descriptors = (struct pl_shader_desc[]) {
            { .desc = { .name = "src", .type = PL_DESC_STORAGE_IMG,
                        .access = PL_DESC_ACCESS_READONLY },
              .binding = { .object = src } },
            { .desc = { .name = "dest", .type = PL_DESC_STORAGE_IMG,
                        .access = PL_DESC_ACCESS_READWRITE },
              .binding = { .object = dst } },
        },
    }));
    REQUIRE(pl_dispatch_compute(dp, pl_dispatch_compute_params(
        .shader = &sh, .dispatch_size = {1, 1, 1},
    )));
    float result = 0;
    REQUIRE(pl_tex_download(gpu, pl_tex_transfer_params(.tex = dst, .ptr = &result)));
    REQUIRE_CMP(result, ==, 3.75f, "f");
    pl_tex_destroy(gpu, &dst);
    pl_tex_destroy(gpu, &src);
}

static void storage_image_integer_tests(pl_gpu gpu, pl_dispatch dp)
{
    const struct {
        const char *format, *body;
        uint32_t expected;
    } tests[] = {
        { "r32u", "imageStore(dest, ivec2(0), uvec4(0xf1234567u));", 0xf1234567u },
        { "r32i", "imageStore(dest, ivec2(0), ivec4(-16777217));", (uint32_t) -16777217 },
    };
    for (int i = 0; i < PL_ARRAY_SIZE(tests); i++) {
        pl_tex storage = pl_tex_create(gpu, pl_tex_params(
            .format = pl_find_named_fmt(gpu, tests[i].format), .w = 1, .h = 1,
            .storable = true, .host_readable = true, .initial_data = &(uint32_t) {0},
        ));
        REQUIRE(storage);
        pl_shader sh = pl_dispatch_begin(dp);
        REQUIRE(pl_shader_custom(sh, &(struct pl_custom_shader) {
            .body = tests[i].body, .compute = true, .compute_group_size = {1, 1},
            .descriptors = &(struct pl_shader_desc) {
                .desc = { .name = "dest", .type = PL_DESC_STORAGE_IMG,
                          .access = PL_DESC_ACCESS_WRITEONLY },
                .binding = { .object = storage },
            },
            .num_descriptors = 1,
        }));
        REQUIRE(pl_dispatch_compute(dp, pl_dispatch_compute_params(
            .shader = &sh, .dispatch_size = {1, 1, 1},
        )));
        uint32_t result = 0;
        REQUIRE(pl_tex_download(gpu, pl_tex_transfer_params(.tex = storage, .ptr = &result)));
        REQUIRE_CMP(result, ==, tests[i].expected, PRIx32);
        pl_tex_destroy(gpu, &storage);
    }
}

static void hdr_peak_test(pl_gpu gpu)
{
    pl_tex src = pl_tex_create(gpu, pl_tex_params(
        .w = TEX_DIM, .h = TEX_DIM, .sampleable = true, .host_writable = true,
        .format = pl_find_named_fmt(gpu, "rgb10a2"),
    ));
    pl_tex dst = pl_tex_create(gpu, pl_tex_params(
        .w = TEX_DIM, .h = TEX_DIM, .renderable = true, .host_readable = true,
        .format = pl_find_named_fmt(gpu, "rgba8"),
    ));
    REQUIRE(src && dst);
    struct pl_frame image = {
        .num_planes = 1, .repr = pl_color_repr_rgb, .color = pl_color_space_hdr10,
        .planes = {{ .texture = src, .components = 3, .component_mapping = {0, 1, 2} }},
    };
    image.color.hdr = pl_hdr_metadata_hdr10;
    image.color.hdr.max_luma = 1200.0f;
    struct pl_frame target = image;
    target.planes[0].texture = dst;
    target.color = pl_color_space_srgb;

    pl_renderer rr = pl_renderer_create(gpu->log, gpu);
    REQUIRE(rr);
    struct pl_peak_detect_params peak = pl_peak_detect_default_params;
    peak.smoothing_period = 0;
    struct pl_render_params render = pl_render_fast_params;
    render.peak_detect_params = &peak;

    const float nits[] = { 120.0f, 600.0f };
    float detected[PL_ARRAY_SIZE(nits)];
    for (int i = 0; i < PL_ARRAY_SIZE(nits); i++) {
        uint32_t pq = roundf(1023.0f * pl_hdr_rescale(PL_HDR_NITS, PL_HDR_PQ, nits[i]));
        uint32_t pixels[TEX_DIM * TEX_DIM];
        for (int j = 0; j < PL_ARRAY_SIZE(pixels); j++)
            pixels[j] = pq | (pq << 10) | (pq << 20) | (3u << 30);
        REQUIRE(pl_tex_upload(gpu, pl_tex_transfer_params(.tex = src, .ptr = pixels)));
        REQUIRE(pl_render_image(rr, &image, &target, &render));
        struct pl_hdr_metadata metadata = {0};
        REQUIRE(pl_renderer_get_hdr_metadata(rr, &metadata));
        detected[i] = pl_hdr_rescale(PL_HDR_PQ, PL_HDR_NITS, metadata.max_pq_y);
        REQUIRE_CMP(detected[i], >, 0.9f * nits[i], "f");
        REQUIRE_CMP(detected[i], <, 1.1f * nits[i], "f");
    }

    uint8_t pixels[TEX_BYTES];
    REQUIRE(pl_tex_download(gpu, pl_tex_transfer_params(.tex = dst, .ptr = pixels)));
    uint8_t dynamic = pixels[0];
    render.peak_detect_params = NULL;
    REQUIRE(pl_render_image(rr, &image, &target, &render));
    REQUIRE(pl_tex_download(gpu, pl_tex_transfer_params(.tex = dst, .ptr = pixels)));
    REQUIRE_CMP(dynamic, >, pixels[0], "d");
    REQUIRE(pl_renderer_get_errors(rr).errors == PL_RENDER_ERR_NONE);
    printf("Metal HDR peak: %.1f and %.1f nits, SDR red %u with detection and %u without\n",
           detected[0], detected[1], dynamic, pixels[0]);

    pl_renderer_destroy(&rr);
    pl_tex_destroy(gpu, &dst);
    pl_tex_destroy(gpu, &src);
}

void metal_compute_tests(pl_metal mtl)
{
    pl_gpu gpu = mtl->gpu;
    compute_dispatch_test(gpu);
    REQUIRE(!pl_pass_create(gpu, &(struct pl_pass_params) {
        .type = PL_PASS_COMPUTE,
        .glsl_shader = "#version 450\n"
            "layout(local_size_x=16, local_size_y=16, local_size_z=8) in;\n"
            "void main() {}\n",
    }));
    REQUIRE(!pl_gpu_is_failed(gpu));
    uniform_buffer_tests(mtl);

    pl_dispatch dp = pl_dispatch_create(gpu->log, gpu);
    REQUIRE(dp);
    storage_image_write_tests(gpu, dp);
    storage_image_readwrite_test(gpu, dp);
    storage_image_integer_tests(gpu, dp);
    pl_dispatch_destroy(&dp);
    hdr_peak_test(gpu);
}
