//
//  Shaders.metal
//
//  Created by Andy Grundman.
//  Ported to VoidLink by Acaki.
//  Copyright (c) 2025 Moonlight Stream. All rights reserved.
//

#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

struct Vertex
{
    float4 position [[ position ]];
    float2 texCoords;
};

// Built by MetalVideoRenderer for the frame's matrix, range and bit depth. The
// constants already include the scale from texture samples to code values, so
// the same shaders serve 8-bit (R8/RG8) and 10-bit (R16/RG16) planes.
struct CscParams
{
    float3 matrix[3];
    float3 offsets;
    // Added to the chroma texture coordinate. Sampling both planes at the same
    // coordinate assumes chroma sits in the middle of each 2x2 luma block, but
    // H.264/HEVC/AV1 4:2:0 puts it on the left luma column by default.
    float2 chromaOffset;
};

constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);

vertex Vertex vs_draw(constant Vertex *vertices [[ buffer(0) ]], uint id [[ vertex_id ]])
{
    return vertices[id];
}

static float4 yuvToRgb(float3 yuv, constant CscParams &cscParams)
{
    yuv -= cscParams.offsets;

    float3 rgb;
    rgb.r = dot(yuv, cscParams.matrix[0]);
    rgb.g = dot(yuv, cscParams.matrix[1]);
    rgb.b = dot(yuv, cscParams.matrix[2]);
    return float4(rgb, 1.0f);
}

fragment float4 ps_draw_biplanar(Vertex v [[ stage_in ]],
                                 constant CscParams &cscParams [[ buffer(0) ]],
                                 texture2d<float> luminancePlane [[ texture(0) ]],
                                 texture2d<float> chrominancePlane [[ texture(1) ]])
{
    float2 chromaCoords = v.texCoords + cscParams.chromaOffset;
    float3 yuv = float3(luminancePlane.sample(s, v.texCoords).r,
                        chrominancePlane.sample(s, chromaCoords).rg);
    return yuvToRgb(yuv, cscParams);
}

fragment float4 ps_draw_triplanar(Vertex v [[ stage_in ]],
                                  constant CscParams &cscParams [[ buffer(0) ]],
                                  texture2d<float> luminancePlane [[ texture(0) ]],
                                  texture2d<float> chrominancePlaneU [[ texture(1) ]],
                                  texture2d<float> chrominancePlaneV [[ texture(2) ]])
{
    float2 chromaCoords = v.texCoords + cscParams.chromaOffset;
    float3 yuv = float3(luminancePlane.sample(s, v.texCoords).r,
                        chrominancePlaneU.sample(s, chromaCoords).r,
                        chrominancePlaneV.sample(s, chromaCoords).r);
    return yuvToRgb(yuv, cscParams);
}

// Shader for packed BGRA format (no color space conversion needed)
fragment float4 ps_draw_bgra(Vertex v [[ stage_in ]],
                             texture2d<float> bgraTexture [[ texture(0) ]])
{
    // BGRA format is already in RGB color space, just sample and return
    return bgraTexture.sample(s, v.texCoords);
}
