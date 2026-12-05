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

#include "formats.h"

struct pl_pass_mtl {
    id<MTLRenderPipelineState> render_pipeline;
    id<MTLComputePipelineState> compute_pipeline;
    MTLSize local_size;
    struct metal_binding *bindings; // one per `params.descriptors` entry
    enum metal_stage_bits pushc_stages;
};

struct metal_encoder {
    id<MTLRenderCommandEncoder> render;
    id<MTLComputeCommandEncoder> compute;
};

bool metal_pass_init(pl_gpu gpu)
{
    struct pl_mtl *p = PL_PRIV(gpu);
    if (!metal_msl_init(gpu))
        return false;

    static const MTLSamplerMinMagFilter filters[PL_TEX_SAMPLE_MODE_COUNT] = {
        [PL_TEX_SAMPLE_NEAREST] = MTLSamplerMinMagFilterNearest,
        [PL_TEX_SAMPLE_LINEAR]  = MTLSamplerMinMagFilterLinear,
    };
    static const MTLSamplerAddressMode addresses[PL_TEX_ADDRESS_MODE_COUNT] = {
        [PL_TEX_ADDRESS_CLAMP]  = MTLSamplerAddressModeClampToEdge,
        [PL_TEX_ADDRESS_REPEAT] = MTLSamplerAddressModeRepeat,
        [PL_TEX_ADDRESS_MIRROR] = MTLSamplerAddressModeMirrorRepeat,
    };

    for (int s = 0; s < PL_TEX_SAMPLE_MODE_COUNT; s++) {
        for (int a = 0; a < PL_TEX_ADDRESS_MODE_COUNT; a++) {
            MTLSamplerDescriptor *desc = [[MTLSamplerDescriptor alloc] init];
            desc.minFilter = desc.magFilter = filters[s];
            desc.sAddressMode = desc.tAddressMode = desc.rAddressMode = addresses[a];
            p->samplers[s][a] = [p->device newSamplerStateWithDescriptor:desc];
            if (!p->samplers[s][a]) {
                PL_ERR(gpu, "Metal: failed creating a sampler state");
                return false;
            }
        }
    }

    return true;
}

void metal_pass_uninit(pl_gpu gpu)
{
    struct pl_mtl *p = PL_PRIV(gpu);
    for (int s = 0; s < PL_TEX_SAMPLE_MODE_COUNT; s++) {
        for (int a = 0; a < PL_TEX_ADDRESS_MODE_COUNT; a++)
            p->samplers[s][a] = nil;
    }
    metal_msl_uninit(gpu);
}

static MTLVertexDescriptor *vertex_descriptor(const struct pl_pass_params *params)
{
    MTLVertexDescriptor *desc = [MTLVertexDescriptor vertexDescriptor];
    for (int i = 0; i < params->num_vertex_attribs; i++) {
        const struct pl_vertex_attrib *va = &params->vertex_attribs[i];
        MTLVertexAttributeDescriptor *attr = desc.attributes[va->location];
        attr.format = metal_format(va->fmt)->vertex;
        attr.offset = va->offset;
        attr.bufferIndex = VERTEX_BUFFER_INDEX;
    }

    desc.layouts[VERTEX_BUFFER_INDEX].stride = params->vertex_stride;
    return desc;
}

static void set_blending(MTLRenderPipelineColorAttachmentDescriptor *color,
                         const struct pl_blend_params *blend)
{
    static const MTLBlendFactor factors[PL_BLEND_MODE_COUNT] = {
        [PL_BLEND_ZERO]                = MTLBlendFactorZero,
        [PL_BLEND_ONE]                 = MTLBlendFactorOne,
        [PL_BLEND_SRC_ALPHA]           = MTLBlendFactorSourceAlpha,
        [PL_BLEND_ONE_MINUS_SRC_ALPHA] = MTLBlendFactorOneMinusSourceAlpha,
    };

    color.blendingEnabled = YES;
    color.sourceRGBBlendFactor = factors[blend->src_rgb];
    color.destinationRGBBlendFactor = factors[blend->dst_rgb];
    color.sourceAlphaBlendFactor = factors[blend->src_alpha];
    color.destinationAlphaBlendFactor = factors[blend->dst_alpha];
}

static id<MTLRenderPipelineState> build_render_pipeline(pl_gpu gpu,
                                                       const struct pl_pass_params *params,
                                                       id<MTLFunction> vs, id<MTLFunction> fs)
{
    struct pl_mtl *p = PL_PRIV(gpu);
    MTLRenderPipelineDescriptor *desc = [[MTLRenderPipelineDescriptor alloc] init];
    desc.vertexFunction = vs;
    desc.fragmentFunction = fs;
    desc.vertexDescriptor = vertex_descriptor(params);
    desc.colorAttachments[0].pixelFormat = metal_format(params->target_format)->pixel;
    if (params->blend_params)
        set_blending(desc.colorAttachments[0], params->blend_params);

    NSError *error = nil;
    id<MTLRenderPipelineState> pipeline =
        [p->device newRenderPipelineStateWithDescriptor:desc error:&error];
    if (!pipeline) {
        PL_ERR(gpu, "Metal: failed creating a render pipeline: %s",
               error ? error.localizedDescription.UTF8String : "no error");
    }

    return pipeline;
}

static id<MTLComputePipelineState> build_compute_pipeline(pl_gpu gpu, id<MTLFunction> fn,
                                                         const uint32_t local_size[3])
{
    struct pl_mtl *p = PL_PRIV(gpu);
    NSError *error = nil;
    id<MTLComputePipelineState> pipeline =
        [p->device newComputePipelineStateWithFunction:fn error:&error];
    if (!pipeline) {
        PL_ERR(gpu, "Metal: failed creating a compute pipeline: %s",
               error ? error.localizedDescription.UTF8String : "no error");
        return nil;
    }

    NSUInteger limit = pipeline.maxTotalThreadsPerThreadgroup;
    limit = PL_MIN(limit, gpu->glsl.max_group_threads);
    uint64_t threads = 1;
    for (int i = 0; i < 3; i++) {
        threads *= local_size[i];
        if (!local_size[i] || local_size[i] > gpu->glsl.max_group_size[i] ||
            threads > limit)
        {
            PL_ERR(gpu, "Metal: invalid compute workgroup size %"PRIu32"x%"PRIu32"x%"PRIu32,
                   local_size[0], local_size[1], local_size[2]);
            return nil;
        }
    }

    return pipeline;
}

void metal_pass_destroy(pl_gpu gpu, pl_pass pass)
{
    @autoreleasepool {
        struct pl_pass_mtl *pass_mtl = PL_PRIV(pass);
        pass_mtl->render_pipeline = nil;
        pass_mtl->compute_pipeline = nil;
        pl_free((void *) pass);
    }
}

pl_pass metal_pass_create(pl_gpu gpu, const struct pl_pass_params *params)
{
    @autoreleasepool {
        if (!metal_gpu_usable(gpu))
            return NULL;

        struct pl_pass_t *pass = pl_zalloc_obj(NULL, pass, struct pl_pass_mtl);
        pass->params = pl_pass_params_copy(pass, params);
        struct pl_pass_mtl *pass_mtl = PL_PRIV(pass);
        struct metal_shaders shaders;
        pl_cache cache = pl_gpu_cache(gpu);
        pl_cache_obj entry;
        if (!metal_compile_shaders(gpu, params, pass, &shaders, cache, &entry))
            goto error;

        pass_mtl->bindings = shaders.bindings;
        pass_mtl->pushc_stages = shaders.pushc_stages;
        if (params->type == PL_PASS_COMPUTE) {
            pass_mtl->compute_pipeline = build_compute_pipeline(
                gpu, shaders.functions[GLSL_SHADER_COMPUTE], shaders.local_size);
            if (!pass_mtl->compute_pipeline)
                goto error;
            pass_mtl->local_size = MTLSizeMake(shaders.local_size[0], shaders.local_size[1],
                                               shaders.local_size[2]);
        } else {
            pass_mtl->render_pipeline = build_render_pipeline(
                gpu, params, shaders.functions[GLSL_SHADER_VERTEX],
                shaders.functions[GLSL_SHADER_FRAGMENT]);
            if (!pass_mtl->render_pipeline)
                goto error;
        }

        if (entry.size)
            pl_cache_set(cache, &entry);
        return pass;

error:
        pl_cache_obj_free(&entry);
        if (shaders.cached && params->type == PL_PASS_COMPUTE)
            pl_cache_set(cache, &entry);
        metal_pass_destroy(gpu, pass);
        return NULL;
    }
}

static void set_buffer(struct metal_encoder enc, enum metal_stage_bits stages,
                       struct metal_slice slice, int index)
{
    if (stages & STAGE_VERTEX)
        [enc.render setVertexBuffer:slice.buf offset:slice.offset atIndex:index];
    if (stages & STAGE_FRAGMENT)
        [enc.render setFragmentBuffer:slice.buf offset:slice.offset atIndex:index];
    if (stages & STAGE_COMPUTE)
        [enc.compute setBuffer:slice.buf offset:slice.offset atIndex:index];
}

static void set_texture(struct metal_encoder enc, id<MTLTexture> tex,
                        id<MTLSamplerState> sampler,
                        const struct metal_binding *b)
{
    if (b->stages & STAGE_VERTEX) {
        [enc.render setVertexTexture:tex atIndex:b->index];
        if (sampler)
            [enc.render setVertexSamplerState:sampler atIndex:b->sampler];
    }
    if (b->stages & STAGE_FRAGMENT) {
        [enc.render setFragmentTexture:tex atIndex:b->index];
        if (sampler)
            [enc.render setFragmentSamplerState:sampler atIndex:b->sampler];
    }
    if (b->stages & STAGE_COMPUTE) {
        [enc.compute setTexture:tex atIndex:b->index];
        if (sampler)
            [enc.compute setSamplerState:sampler atIndex:b->sampler];
    }
}

static void set_push_constants(struct metal_encoder enc, pl_pass pass,
                               const void *data)
{
    const struct pl_pass_mtl *pass_mtl = PL_PRIV(pass);
    size_t size = PL_ALIGN2(pass->params.push_constants_size, MSL_STRUCT_ALIGN);
    if (pass_mtl->pushc_stages & STAGE_VERTEX)
        [enc.render setVertexBytes:data length:size atIndex:PUSHC_BUFFER_INDEX];
    if (pass_mtl->pushc_stages & STAGE_FRAGMENT)
        [enc.render setFragmentBytes:data length:size atIndex:PUSHC_BUFFER_INDEX];
    if (pass_mtl->pushc_stages & STAGE_COMPUTE)
        [enc.compute setBytes:data length:size atIndex:PUSHC_BUFFER_INDEX];
}

static bool prepare_uniform_buffers(pl_gpu gpu, struct metal_cmd *cmd,
                                    const struct pl_pass_run_params *params,
                                    struct metal_slice *buffers)
{
    const struct pl_mtl *p = PL_PRIV(gpu);
    uint64_t completed_seq = atomic_load(&p->completed_seq);
    pl_pass pass = params->pass;
    const struct pl_pass_mtl *pass_mtl = PL_PRIV(pass);

    for (int i = 0; i < pass->params.num_descriptors; i++) {
        const struct metal_binding *b = &pass_mtl->bindings[i];
        if (!b->stages || pass->params.descriptors[i].type != PL_DESC_BUF_UNIFORM)
            continue;

        pl_buf buf = params->desc_bindings[i].object;
        const struct pl_buf_mtl *buf_mtl = PL_PRIV(buf);
        if (atomic_load(&buf_mtl->last_use) > completed_seq)
            continue;

        buffers[b->index] = metal_cmd_copy(gpu, cmd, buf_mtl->buf.contents,
                                            buf->params.size);
        if (!buffers[b->index].buf)
            return false;
    }
    return true;
}

static void bind_descriptors(pl_gpu gpu, struct metal_cmd *cmd,
                             struct metal_encoder enc,
                             const struct pl_pass_run_params *params,
                             const struct metal_slice *buffers)
{
    struct pl_mtl *p = PL_PRIV(gpu);
    pl_pass pass = params->pass;
    const struct pl_pass_mtl *pass_mtl = PL_PRIV(pass);

    for (int i = 0; i < pass->params.num_descriptors; i++) {
        const struct metal_binding *b = &pass_mtl->bindings[i];
        struct pl_desc_binding db = params->desc_bindings[i];
        if (!b->stages)
            continue;

        enum pl_desc_type type = pass->params.descriptors[i].type;
        switch (type) {
        case PL_DESC_BUF_UNIFORM:
        case PL_DESC_BUF_STORAGE: {
            struct metal_slice slice = buffers[b->index];
            if (!slice.buf) {
                pl_buf buf = db.object;
                struct pl_buf_mtl *buf_mtl = PL_PRIV(buf);
                slice = (struct metal_slice) { buf_mtl->buf, 0 };
                metal_cmd_use(cmd, &buf_mtl->last_use);
            }
            set_buffer(enc, b->stages, slice, b->index);
            break;
        }
        case PL_DESC_SAMPLED_TEX:
        case PL_DESC_STORAGE_IMG: {
            pl_tex tex = db.object;
            struct pl_tex_mtl *tex_mtl = PL_PRIV(tex);
            id<MTLSamplerState> sampler = type == PL_DESC_SAMPLED_TEX
                                       ? p->samplers[db.sample_mode][db.address_mode] : nil;
            set_texture(enc, tex_mtl->tex, sampler, b);
            metal_cmd_use(cmd, &tex_mtl->last_use);
            break;
        }
        default:
            pl_unreachable();
        }
    }
}

static bool prepare_vertices(pl_gpu gpu, struct metal_cmd *cmd,
                             const struct pl_pass_run_params *params,
                             struct metal_slice *vertices, struct metal_slice *indices)
{
    if (params->vertex_data) {
        *vertices = metal_cmd_copy(gpu, cmd, params->vertex_data, pl_vertex_buf_size(params));
    } else {
        struct pl_buf_mtl *buf_mtl = PL_PRIV(params->vertex_buf);
        *vertices = (struct metal_slice) { buf_mtl->buf, params->buf_offset };
    }

    if (!vertices->buf)
        return false;

    if (params->index_data) {
        *indices = metal_cmd_copy(gpu, cmd, params->index_data, pl_index_buf_size(params));
    } else if (params->index_buf) {
        struct pl_buf_mtl *buf_mtl = PL_PRIV(params->index_buf);
        *indices = (struct metal_slice) { buf_mtl->buf, params->index_offset };
    }
    return indices->buf || (!params->index_data && !params->index_buf);
}

static void draw(struct metal_cmd *cmd, id<MTLRenderCommandEncoder> enc,
                 const struct pl_pass_run_params *params,
                 struct metal_slice vertices, struct metal_slice indices)
{
    static const MTLPrimitiveType prims[PL_PRIM_TYPE_COUNT] = {
        [PL_PRIM_TRIANGLE_LIST]  = MTLPrimitiveTypeTriangle,
        [PL_PRIM_TRIANGLE_STRIP] = MTLPrimitiveTypeTriangleStrip,
    };
    static const MTLIndexType index_types[PL_INDEX_FORMAT_COUNT] = {
        [PL_INDEX_UINT16] = MTLIndexTypeUInt16,
        [PL_INDEX_UINT32] = MTLIndexTypeUInt32,
    };

    if (params->vertex_buf) {
        struct pl_buf_mtl *buf_mtl = PL_PRIV(params->vertex_buf);
        metal_cmd_use(cmd, &buf_mtl->last_use);
    }
    if (params->index_buf) {
        struct pl_buf_mtl *buf_mtl = PL_PRIV(params->index_buf);
        metal_cmd_use(cmd, &buf_mtl->last_use);
    }

    MTLPrimitiveType prim = prims[params->pass->params.vertex_type];
    [enc setVertexBuffer:vertices.buf offset:vertices.offset atIndex:VERTEX_BUFFER_INDEX];
    if (indices.buf) {
        [enc drawIndexedPrimitives:prim
                        indexCount:params->vertex_count
                         indexType:index_types[params->index_fmt]
                       indexBuffer:indices.buf
                 indexBufferOffset:indices.offset];
    } else {
        [enc drawPrimitives:prim vertexStart:0 vertexCount:params->vertex_count];
    }
}

static void encode_draw(pl_gpu gpu, struct metal_cmd *cmd,
                        const struct pl_pass_run_params *params,
                        const struct metal_slice *buffers, const void *push_constants)
{
    pl_pass pass = params->pass;
    const struct pl_pass_mtl *pass_mtl = PL_PRIV(pass);
    struct pl_tex_mtl *target = PL_PRIV(params->target);
    struct metal_slice vertices, indices = {0};
    if (!prepare_vertices(gpu, cmd, params, &vertices, &indices)) {
        PL_ERR(gpu, "Metal: failed preparing a pass, dropping its draw");
        return;
    }

    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = target->tex;
    rp.colorAttachments[0].loadAction = pass->params.load_target
                                      ? MTLLoadActionLoad : MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;

    struct metal_timer_sample sample = metal_timer_begin(gpu, params->timer);
    if (sample.buffer) {
        MTLRenderPassSampleBufferAttachmentDescriptor *attachment = rp.sampleBufferAttachments[0];
        attachment.sampleBuffer = sample.buffer;
        attachment.startOfVertexSampleIndex = sample.index;
        attachment.endOfVertexSampleIndex = sample.index + 1;
        attachment.startOfFragmentSampleIndex = sample.index + 2;
        attachment.endOfFragmentSampleIndex = sample.index + 3;
    }

    id<MTLRenderCommandEncoder> enc = [cmd->buf renderCommandEncoderWithDescriptor:rp];
    if (!enc) {
        PL_ERR(gpu, "Metal: failed creating render command encoder");
        return;
    }

    pl_rect2d vp = params->viewport, sc = params->scissors;
    [enc setRenderPipelineState:pass_mtl->render_pipeline];
    [enc setViewport:(MTLViewport) {
        .originX = vp.x0, .originY = vp.y0,
        .width = pl_rect_w(vp), .height = pl_rect_h(vp),
        .znear = 0.0, .zfar = 1.0,
    }];
    [enc setScissorRect:(MTLScissorRect) {
        .x = sc.x0, .y = sc.y0,
        .width = pl_rect_w(sc), .height = pl_rect_h(sc),
    }];
    struct metal_encoder encoder = { .render = enc };
    set_push_constants(encoder, pass, push_constants);
    bind_descriptors(gpu, cmd, encoder, params, buffers);
    draw(cmd, enc, params, vertices, indices);
    [enc endEncoding];

    if (sample.buffer)
        metal_timer_end(cmd, params->timer, sample, METAL_TIMER_RENDER);
    metal_cmd_use(cmd, &target->last_use);
    metal_cmd_retain(cmd, pass_mtl->render_pipeline);
}

static void encode_dispatch(pl_gpu gpu, struct metal_cmd *cmd,
                            const struct pl_pass_run_params *params,
                            const struct metal_slice *buffers, const void *push_constants)
{
    pl_pass pass = params->pass;
    const struct pl_pass_mtl *pass_mtl = PL_PRIV(pass);
    struct metal_timer_sample sample = metal_timer_begin(gpu, params->timer);
    id<MTLComputeCommandEncoder> enc;
    if (sample.buffer) {
        MTLComputePassDescriptor *desc = [MTLComputePassDescriptor computePassDescriptor];
        MTLComputePassSampleBufferAttachmentDescriptor *attachment =
            desc.sampleBufferAttachments[0];
        attachment.sampleBuffer = sample.buffer;
        attachment.startOfEncoderSampleIndex = sample.index;
        attachment.endOfEncoderSampleIndex = sample.index + 1;
        enc = [cmd->buf computeCommandEncoderWithDescriptor:desc];
    } else {
        enc = [cmd->buf computeCommandEncoder];
    }
    if (!enc) {
        PL_ERR(gpu, "Metal: failed creating compute command encoder");
        return;
    }

    [enc setComputePipelineState:pass_mtl->compute_pipeline];
    struct metal_encoder encoder = { .compute = enc };
    set_push_constants(encoder, pass, push_constants);
    bind_descriptors(gpu, cmd, encoder, params, buffers);
    const int *groups = params->compute_groups;
    [enc dispatchThreadgroups:MTLSizeMake(groups[0], groups[1], groups[2])
        threadsPerThreadgroup:pass_mtl->local_size];
    [enc endEncoding];
    if (sample.buffer)
        metal_timer_end(cmd, params->timer, sample, METAL_TIMER_ENCODER);
    metal_cmd_retain(cmd, pass_mtl->compute_pipeline);
}

void metal_pass_run(pl_gpu gpu, const struct pl_pass_run_params *params)
{
    @autoreleasepool {
        bool compute = params->pass->params.type == PL_PASS_COMPUTE;
        const int *groups = params->compute_groups;
        if (compute && (!groups[0] || !groups[1] || !groups[2]))
            return;

        if (!metal_gpu_usable(gpu))
            return;

        struct metal_cmd *cmd = metal_cmd_begin(gpu);
        if (!cmd)
            return;

        const struct pl_pass_mtl *pass_mtl = PL_PRIV(params->pass);
        struct metal_slice buffers[METAL_MAX_BUFFERS] = {0};
        uint8_t push_constants[METAL_MAX_SET_BYTES];
        if (pass_mtl->pushc_stages) {
            size_t size = params->pass->params.push_constants_size;
            memcpy(push_constants, params->push_constants, size);
            memset(push_constants + size, 0, PL_ALIGN2(size, MSL_STRUCT_ALIGN) - size);
        }

        if (!prepare_uniform_buffers(gpu, cmd, params, buffers)) {
            PL_ERR(gpu, "Metal: failed preparing uniform buffers, dropping the pass");
        } else if (compute) {
            encode_dispatch(gpu, cmd, params, buffers, push_constants);
        } else {
            encode_draw(gpu, cmd, params, buffers, push_constants);
        }
        metal_cmd_end(gpu, cmd);
    }
}
