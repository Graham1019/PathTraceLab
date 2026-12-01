#include <metal_stdlib>
using namespace metal;

struct ProbeInput {
    float4 position;
    uint id;
    uint flags;
    uint tag;
    uint reserved;
};
struct ProbeOutput {
    uint4 positionBits;
    uint4 metadata;
};

kernel void pt_probe(device const ProbeInput* input [[buffer(0)]],
                     device ProbeOutput* output [[buffer(1)]],
                     constant uint& count [[buffer(2)]],
                     uint i [[thread_position_in_grid]]) {
    if (i >= count) return;
    const ProbeInput v = input[i];
    output[i].positionBits = as_type<uint4>(v.position.zxyw);
    output[i].metadata = uint4(v.flags, v.tag, v.reserved, v.id);
}

kernel void pt_pattern(device float4* film [[buffer(0)]],
                       constant uint2& size [[buffer(1)]],
                       uint2 p [[thread_position_in_grid]]) {
    if (any(p >= size)) return;
    const float2 ramp = float2(p) / float2(max(size - 1u, uint2(1u)));
    const float blue = ((p.x / 32u + p.y / 32u) & 1u) ? 0.75f : 0.25f;
    film[p.y * size.x + p.x] = float4(ramp, blue, 1.0f);
}

struct Raster {
    float4 position [[position]];
};

vertex Raster pt_fullscreen(uint vertexId [[vertex_id]]) {
    const float2 p = float2((vertexId << 1u) & 2u, vertexId & 2u);
    return {float4(2.0f * p - 1.0f, 0.0f, 1.0f)};
}

fragment float4 pt_present(Raster in [[stage_in]],
                           device const float4* film [[buffer(0)]],
                           constant uint2& size [[buffer(1)]]) {
    const uint2 p = min(uint2(in.position.xy), size - 1u);
    return film[p.y * size.x + p.x];
}
