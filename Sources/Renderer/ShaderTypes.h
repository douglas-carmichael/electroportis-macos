// Shared by Swift (as a bridging header) and Metal.
#pragma once
#include <simd/simd.h>

/// One square, ready to draw.
typedef struct {
    simd_float4x4 toEye;    // from the unit square's plane to eye space
    simd_float4 fill;       // linear Display P3
    simd_float4 line;       // linear Display P3; w is 0 without an outline
} TileInstance;

typedef struct {
    simd_float4x4 projection;
    simd_float2 viewport;   // pixels
    float lineWidth;        // pixels
    float glow;             // 0...1
    float headroom;         // brightest displayable value; 1 is SDR white
    float fade;             // 0...1, for starting up
    float time;             // seconds, for the drifting lights
    float trailDecay;       // what is left of the last frame's light trails
} FrameUniforms;

#define TILE_HALF_SIZE 0.1f
#define VERTICES_PER_TILE 30
