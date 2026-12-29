#include <metal_stdlib>
#include <metal_raytracing>
#include "ShaderTypes.h"
using namespace metal;

// MARK: - Tiles
//
// A tile is 30 vertices in one instanced draw: 6 for the square, then 4 edges as
// screen-space quads of 6. Instances rasterise in order and there is no depth
// buffer, which reproduces the original's painter's algorithm: each tile's
// outline covers its own fill, and the next tile covers both.

struct TileVertex {
    float4 position [[position]];
    float3 eye;
    float2 local;                       // -1...1 across the square
    float edge;                         // -1...1 across an outline
    uint tile [[flat]];
    bool isLine [[flat]];
};

constant float2 corners[4] = {{-1, -1}, {1, -1}, {1, 1}, {-1, 1}};
constant uint squareIndices[6] = {0, 1, 2, 0, 2, 3};
constant float nearW = 0.01;

vertex TileVertex tileVertex(uint vid [[vertex_id]],
                             uint tile [[instance_id]],
                             constant TileInstance *tiles [[buffer(0)]],
                             constant FrameUniforms &u [[buffer(1)]])
{
    constant TileInstance &t = tiles[tile];
    TileVertex out;
    out.tile = tile;
    out.edge = 0;
    out.isLine = vid >= 6;

    if (!out.isLine) {
        out.local = corners[squareIndices[vid]];
        float4 eye = t.toEye * float4(out.local * TILE_HALF_SIZE, 0, 1);
        out.eye = eye.xyz;
        out.position = u.projection * eye;
        return out;
    }

    uint side = (vid - 6) / 6, k = (vid - 6) % 6;
    // Corner of the edge's quad: which end, and which side of the line.
    bool atEnd = k == 1 || k == 2 || k == 4;
    float across = (k == 2 || k == 4 || k == 5) ? 1 : -1;

    float2 la = corners[side], lb = corners[(side + 1) % 4];
    float4 ea = t.toEye * float4(la * TILE_HALF_SIZE, 0, 1);
    float4 eb = t.toEye * float4(lb * TILE_HALF_SIZE, 0, 1);
    float4 a = u.projection * ea, b = u.projection * eb;

    if (t.line.w == 0 || (a.w < nearW && b.w < nearW)) {
        out.position = float4(0, 0, -1, 1);     // nothing to draw: clipped away
        out.eye = 0; out.local = 0;
        return out;
    }
    // Clip against the near plane here, as widening needs both ends projected.
    if (a.w < nearW) {
        float s = (nearW - a.w) / (b.w - a.w);
        a = mix(a, b, s); ea = mix(ea, eb, s); la = mix(la, lb, s);
    } else if (b.w < nearW) {
        float s = (nearW - b.w) / (a.w - b.w);
        b = mix(b, a, s); eb = mix(eb, ea, s); lb = mix(lb, la, s);
    }

    float2 pa = a.xy / a.w * u.viewport / 2, pb = b.xy / b.w * u.viewport / 2;
    float2 along = pb - pa;
    float len = length(along);
    along = len > 1e-4 ? along / len : float2(1, 0);
    float2 normal = float2(-along.y, along.x);
    float halfWidth = u.lineWidth / 2;
    // Running past the ends by half the width gives square, closed corners.
    float2 offset = normal * across * halfWidth + along * (atEnd ? halfWidth : -halfWidth);

    float4 p = atEnd ? b : a;
    p.xy += offset / (u.viewport / 2) * p.w;
    out.position = p;
    out.eye = atEnd ? eb.xyz : ea.xyz;
    out.local = atEnd ? lb : la;
    out.edge = across;
    return out;
}

// MARK: Classic

/// Flat colour, as SGI's hardware drew it.
fragment half4 classicFragment(TileVertex in [[stage_in]],
                               constant TileInstance *tiles [[buffer(0)]])
{
    constant TileInstance &t = tiles[in.tile];
    return half4(half3(in.isLine ? t.line.rgb : t.fill.rgb), 1);
}

// MARK: Lighting shared by Luminous and Mirror

static float3 tileNormal(constant TileInstance &t)
{
    return normalize(t.toEye[2].xyz);
}

/// The outline is a light source: its brightness goes past SDR white, up to
/// whatever the display can show. A black outline stays black.
static float3 emission(constant TileInstance &t, float glow)
{
    return t.line.rgb * (1.0 + 3.5 * glow);
}

/// A dark room with three long, soft lights drifting slowly round.
static float3 studio(float3 d, float time)
{
    float3 light = float3(0.006, 0.008, 0.014) * (1 + d.y);
    const float3 tint[3] = {{1.0, 0.93, 0.84}, {0.62, 0.78, 1.0}, {1.0, 0.72, 0.86}};
    for (int i = 0; i < 3; ++i) {
        float a = time * (0.05 + 0.017 * i) + i * 2.1;
        float3 axis = normalize(float3(sin(a), 0.55 - 0.5 * i, cos(a)));
        float3 side = normalize(cross(axis, float3(0, 1, 0)));
        float3 up = cross(side, axis);
        float z = dot(d, axis);
        if (z <= 0) continue;
        float2 p = float2(dot(d, side), dot(d, up)) / z;
        float2 q = abs(p) - float2(1.4, 0.22);
        float outside = length(max(q, 0.0));
        light += tint[i] * 1.6 * exp(-outside * outside * 9);
    }
    return light;
}

static float fresnel(float cosine, float f0)
{
    return f0 + (1 - f0) * pow(saturate(1 - cosine), 5.0);
}

// MARK: Luminous

/// Tinted glass lit from its own edges.
fragment half4 luminousFragment(TileVertex in [[stage_in]],
                                constant TileInstance *tiles [[buffer(0)]],
                                constant FrameUniforms &u [[buffer(1)]])
{
    constant TileInstance &t = tiles[in.tile];
    if (in.isLine)
        return half4(half3(emission(t, u.glow)), 1);

    float3 v = normalize(in.eye);
    float3 n = tileNormal(t);
    n = dot(n, v) > 0 ? -n : n;
    float facing = -dot(n, v);

    // Distance to the nearest edge, 0 at the edge and 1 at the centre.
    float inset = 1 - max(abs(in.local.x), abs(in.local.y));
    float rim = exp(-inset * 9);

    float3 color = t.fill.rgb * (0.55 + 0.45 * facing);
    color += t.line.rgb * rim * 0.55 * (0.3 + u.glow);
    color += studio(reflect(v, n), u.time) * fresnel(facing, 0.06);

    float opacity = mix(0.80, 0.97, max(rim, 1 - facing));
    return half4(half3(color), half(opacity));
}

// MARK: Mirror

/// Polished metal: each visible pixel traces rays through the strand, so tiles
/// reflect one another. The fills are opaque, so Apple GPUs' hidden surface
/// removal discards covered tiles before this runs: one shaded tile per sample
/// group however deep the stack.
fragment half4 mirrorFragment(TileVertex in [[stage_in]],
                              constant TileInstance *tiles [[buffer(0)]],
                              constant FrameUniforms &u [[buffer(1)]],
                              raytracing::primitive_acceleration_structure scene [[buffer(2)]])
{
    constant TileInstance &t = tiles[in.tile];
    if (in.isLine)
        return half4(half3(emission(t, u.glow)), 1);

    raytracing::intersector<raytracing::triangle_data> tracer;
    tracer.assume_geometry_type(raytracing::geometry_type::triangle);
    tracer.force_opacity(raytracing::forced_opacity::opaque);

    float3 direction = normalize(in.eye), origin = in.eye;
    float3 n = tileNormal(t);
    n = dot(n, direction) > 0 ? -n : n;
    float cosine = -dot(n, direction);

    float3 color = t.fill.rgb * 0.16;
    // Metal: reflections take on its colour, and turn white at grazing angles.
    float3 tint = mix(0.30 + 0.70 * t.fill.rgb, float3(1), fresnel(cosine, 0.0)) * 0.85;

    for (int bounce = 0; bounce < 2; ++bounce) {
        direction = reflect(direction, n);
        raytracing::ray r(origin + n * 1e-3, direction, 0.0, 100.0);
        auto hit = tracer.intersect(r, scene);
        if (hit.type == raytracing::intersection_type::none) {
            color += tint * studio(direction, u.time);
            break;
        }

        // Two triangles a tile, corners 0-1-2 and 0-2-3.
        constant TileInstance &h = tiles[hit.primitive_id / 2];
        float2 b = hit.triangle_barycentric_coord;
        float2 local = (hit.primitive_id & 1)
            ? corners[0] * (1 - b.x - b.y) + corners[2] * b.x + corners[3] * b.y
            : corners[0] * (1 - b.x - b.y) + corners[1] * b.x + corners[2] * b.y;
        float inset = 1 - max(abs(local.x), abs(local.y));
        float line = h.line.w * (1 - smoothstep(0.03, 0.07, inset));

        color += tint * mix(h.fill.rgb * 0.45, emission(h, u.glow), line);

        origin = origin + n * 1e-3 + direction * hit.distance;
        n = tileNormal(h);
        n = dot(n, direction) > 0 ? -n : n;
        tint *= (0.30 + 0.70 * h.fill.rgb) * 0.6 * (1 - line);
    }
    return half4(half3(color), 1);
}

// MARK: - Bloom
//
// A pyramid of half-size textures: blur on the way down, add on the way up.

constexpr sampler linearClamp(filter::linear, address::clamp_to_edge);

kernel void bloomDown(texture2d<half> source [[texture(0)]],
                      texture2d<half, access::write> target [[texture(1)]],
                      constant uint &level [[buffer(0)]],
                      uint2 id [[thread_position_in_grid]])
{
    float2 uv = (float2(id) + 0.5) / float2(target.get_width(), target.get_height());
    float2 d = 1.0 / float2(source.get_width(), source.get_height());
    // Five overlapping 2x2 boxes over a 6x6 texel area.
    const float2 at[5] = {{0, 0}, {-2, -2}, {2, -2}, {-2, 2}, {2, 2}};
    half3 sum = 0;
    half total = 0;
    for (int i = 0; i < 5; ++i) {
        half3 c = source.sample(linearClamp, uv + at[i] * d).rgb;
        half w = i == 0 ? 2.0h : 1.0h;
        // On the first level, weigh down lone bright pixels so they don't flicker.
        if (level == 0)
            w /= 1 + max3(c.r, c.g, c.b);
        sum += c * w;
        total += w;
    }
    target.write(half4(sum / total, 1), id);
}

kernel void bloomUp(texture2d<half> smaller [[texture(0)]],
                    texture2d<half> same [[texture(1)]],
                    texture2d<half, access::write> target [[texture(2)]],
                    uint2 id [[thread_position_in_grid]])
{
    float2 uv = (float2(id) + 0.5) / float2(target.get_width(), target.get_height());
    float2 d = 1.0 / float2(smaller.get_width(), smaller.get_height());
    half3 sum = smaller.sample(linearClamp, uv).rgb * 4;
    sum += (smaller.sample(linearClamp, uv + d * float2(-1, 0)).rgb
          + smaller.sample(linearClamp, uv + d * float2(1, 0)).rgb
          + smaller.sample(linearClamp, uv + d * float2(0, -1)).rgb
          + smaller.sample(linearClamp, uv + d * float2(0, 1)).rgb) * 2;
    sum += smaller.sample(linearClamp, uv + d * float2(-1, -1)).rgb
         + smaller.sample(linearClamp, uv + d * float2(1, -1)).rgb
         + smaller.sample(linearClamp, uv + d * float2(-1, 1)).rgb
         + smaller.sample(linearClamp, uv + d * float2(1, 1)).rgb;
    target.write(half4(mix(same.read(id).rgb, sum / 16, 0.62h), 1), id);
}

// MARK: - Light trails

/// A long exposure: each pixel remembers the brightest light it saw, fading.
/// Works at half resolution, spreading slightly as it ages.
kernel void lightTrails(texture2d<half> before [[texture(0)]],
                        texture2d<half> now [[texture(1)]],
                        texture2d<half, access::write> target [[texture(2)]],
                        constant FrameUniforms &u [[buffer(0)]],
                        uint2 id [[thread_position_in_grid]])
{
    half3 light = now.read(id).rgb;
    if (u.trailDecay > 0) {
        float2 size = float2(target.get_width(), target.get_height());
        float2 uv = (float2(id) + 0.5) / size, d = 0.35 / size;
        half3 old = (before.sample(linearClamp, uv + d * float2(-1, -1)).rgb
                   + before.sample(linearClamp, uv + d * float2(1, -1)).rgb
                   + before.sample(linearClamp, uv + d * float2(-1, 1)).rgb
                   + before.sample(linearClamp, uv + d * float2(1, 1)).rgb) / 4;
        light = max(light, old * half(u.trailDecay));
    }
    target.write(half4(light, 1), id);
}

// MARK: - Output

struct ScreenVertex {
    float4 position [[position]];
    float2 uv;
};

vertex ScreenVertex screenVertex(uint vid [[vertex_id]])
{
    float2 p = float2((vid << 1) & 2, vid & 2);
    return {float4(p * 2 - 1, 0, 1), float2(p.x, 1 - p.y)};
}

/// Leaves everything up to a knee alone and eases the rest towards the
/// display's peak, keeping the hue. With HDR headroom the knee moves up too.
static float3 fitToDisplay(float3 c, float peak)
{
    float knee = 0.7 * peak;
    float m = max3(c.r, c.g, c.b);
    if (m <= knee) return c;
    float room = peak - knee;
    float mapped = peak - room * room / (m - knee + room);
    float3 scaled = c * (mapped / m);
    // Very bright light washes out towards white, as it does to the eye.
    return mix(scaled, float3(mapped), 0.35 * saturate((m - knee) / (6 * peak)));
}

fragment float4 classicOutput(ScreenVertex in [[stage_in]],
                              constant FrameUniforms &u [[buffer(1)]],
                              texture2d<float> scene [[texture(0)]])
{
    return float4(scene.sample(linearClamp, in.uv).rgb * u.fade, 1);
}

fragment float4 glowOutput(ScreenVertex in [[stage_in]],
                           constant FrameUniforms &u [[buffer(1)]],
                           texture2d<float> scene [[texture(0)]],
                           texture2d<float> bloom [[texture(1)]],
                           texture2d<float> trails [[texture(2)]])
{
    float3 c = scene.sample(linearClamp, in.uv).rgb;
    // Behind the tiles: only shows where the picture is darker.
    c = max(c, trails.sample(linearClamp, in.uv).rgb * 0.30);
    c += bloom.sample(linearClamp, in.uv).rgb * 1.1 * u.glow;
    c = fitToDisplay(c, u.headroom);
    // Break up banding in the dark falloff of the bloom.
    float noise = fract(52.9829189 * fract(dot(in.position.xy, float2(0.06711056, 0.00583715))));
    c += (noise - 0.5) * pow(max(c, 0.0), 0.58) / 106;     // one 8-bit step
    return float4(max(c, 0.0) * u.fade, 1);
}
