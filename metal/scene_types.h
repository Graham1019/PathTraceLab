#ifndef PATH_TRACE_LAB_SCENE_TYPES_H
#define PATH_TRACE_LAB_SCENE_TYPES_H

#ifdef __METAL_VERSION__
#include <metal_stdlib>
using namespace metal;
using PtF4 = float4;
using PtU4 = uint4;
using PtRGB = packed_float3;
#else
#include <cstddef>
#include <cstdint>
#include <type_traits>
struct PtRGB { float x, y, z; };
struct alignas(16) PtF4 { float x, y, z, w; };
struct alignas(16) PtU4 { std::uint32_t x, y, z, w; };
#endif

// A packed RGB pair has a 24-byte array stride in host memory and MSL.
struct PtFilmSum {
    PtRGB high, correction;
};

struct PtPrimitive {
    PtF4 a, b, c; // a.w = sphere radius, xyz hold center or triangle vertices
    PtU4 meta; // kind (0 sphere, 1 triangle), material, reserved, reserved
};
struct PtNode {
    PtF4 low, high;
    PtU4 meta; // left, right, index-array begin, count (0 = interior)
};
struct PtMaterial {
    PtF4 color, emission; // color.w = roughness; emission.w = IOR
    PtU4 meta; // material type (0 Lambert, 1 GGX, 2 glass)
};
struct PtLight {
    PtF4 origin, u, v, normal; // origin.w = area
    PtU4 meta; // first primitive (of two), material
};
struct PtRay {
    PtF4 origin, direction; // w components hold tMin and tMax, respectively
};
struct PtHit {
    PtF4 normalT, position, error;
    PtU4 meta; // primitive, material, frontFace, anyHit (miss IDs are UINT32_MAX)
};
struct PtSceneInfo {
    PtU4 counts, extra; // primitives/nodes/indices/materials; lights/depth/stack capacity/reserved
    PtF4 environment, eye, forward, right, up; // forward.w = tan(vertical FOV / 2)
};

#ifndef __METAL_VERSION__
#define PT_RECORD(T, S) static_assert(sizeof(T) == S && alignof(T) == 16 && \
    std::is_standard_layout_v<T> && std::is_trivially_copyable_v<T>)
#define PT_FIELD(T, F, O) static_assert(offsetof(T, F) == O)
static_assert(sizeof(PtRGB) == 12 && alignof(PtRGB) == 4);
static_assert(sizeof(PtFilmSum) == 24 && alignof(PtFilmSum) == 4);
static_assert(std::is_standard_layout_v<PtFilmSum> && std::is_trivially_copyable_v<PtFilmSum>);
PT_FIELD(PtRGB,x,0); PT_FIELD(PtRGB,y,4); PT_FIELD(PtRGB,z,8);
PT_FIELD(PtFilmSum,high,0); PT_FIELD(PtFilmSum,correction,12);
PT_RECORD(PtF4, 16); PT_RECORD(PtU4, 16);
PT_FIELD(PtF4,x,0); PT_FIELD(PtF4,y,4); PT_FIELD(PtF4,z,8); PT_FIELD(PtF4,w,12);
PT_FIELD(PtU4,x,0); PT_FIELD(PtU4,y,4); PT_FIELD(PtU4,z,8); PT_FIELD(PtU4,w,12);
PT_RECORD(PtPrimitive,64); PT_FIELD(PtPrimitive,a,0); PT_FIELD(PtPrimitive,b,16); PT_FIELD(PtPrimitive,c,32); PT_FIELD(PtPrimitive,meta,48);
PT_RECORD(PtNode,48); PT_FIELD(PtNode,low,0); PT_FIELD(PtNode,high,16); PT_FIELD(PtNode,meta,32);
PT_RECORD(PtMaterial,48); PT_FIELD(PtMaterial,color,0); PT_FIELD(PtMaterial,emission,16); PT_FIELD(PtMaterial,meta,32);
PT_RECORD(PtLight,80); PT_FIELD(PtLight,origin,0); PT_FIELD(PtLight,u,16); PT_FIELD(PtLight,v,32); PT_FIELD(PtLight,normal,48); PT_FIELD(PtLight,meta,64);
PT_RECORD(PtRay,32); PT_FIELD(PtRay,origin,0); PT_FIELD(PtRay,direction,16);
PT_RECORD(PtHit,64); PT_FIELD(PtHit,normalT,0); PT_FIELD(PtHit,position,16); PT_FIELD(PtHit,error,32); PT_FIELD(PtHit,meta,48);
PT_RECORD(PtSceneInfo,112); PT_FIELD(PtSceneInfo,counts,0); PT_FIELD(PtSceneInfo,extra,16); PT_FIELD(PtSceneInfo,environment,32); PT_FIELD(PtSceneInfo,eye,48); PT_FIELD(PtSceneInfo,forward,64); PT_FIELD(PtSceneInfo,right,80); PT_FIELD(PtSceneInfo,up,96);
#undef PT_FIELD
#undef PT_RECORD
#endif
#endif
