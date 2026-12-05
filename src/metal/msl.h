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

#pragma once

#import <Metal/Metal.h>

#include "../gpu.h"
#include "../glsl/utils.h"
#include "msl_target.h"

// Buffer argument table layout, the same in all stages
#define VERTEX_BUFFER_INDEX     0
#define PUSHC_BUFFER_INDEX      1
#define FIRST_DESC_BUFFER_INDEX 2
#define METAL_MAX_BUFFERS       31

#define METAL_STAGES 3

enum metal_stage_bits {
    STAGE_VERTEX   = 1 << GLSL_SHADER_VERTEX,
    STAGE_FRAGMENT = 1 << GLSL_SHADER_FRAGMENT,
    STAGE_COMPUTE  = 1 << GLSL_SHADER_COMPUTE,
    STAGE_RASTER   = STAGE_VERTEX | STAGE_FRAGMENT,
};

// MSL argument table entries of a descriptor, and the stages using it
struct metal_binding {
    int index;   // buffer or texture index
    int sampler; // sampler index of a sampled texture
    enum metal_stage_bits stages;
};

// The compiled shaders of a pass, with the stages using its push
// constants and the argument table entries of its descriptors
struct metal_shaders {
    id<MTLFunction> functions[METAL_STAGES];
    struct metal_binding *bindings; // one per `pl_pass_params.descriptors` entry
    enum metal_stage_bits pushc_stages;
    uint32_t local_size[3];
    bool cached;
};

// Creates the shader compiler, or logs an error and returns false.
// `metal_msl_uninit` is safe after a failure.
bool metal_msl_init(pl_gpu gpu);
void metal_msl_uninit(pl_gpu gpu);

// Builds the shader functions of `params`. `bindings` is allocated on
// `alloc`. The caller owns the returned cache entry, if any.
bool metal_compile_shaders(pl_gpu gpu, const struct pl_pass_params *params,
                           void *alloc, struct metal_shaders *out,
                           pl_cache cache, pl_cache_obj *entry);
