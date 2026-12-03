#pragma once
#include "probe.hpp"
#include "scene_types.h"
#include "pt/transport.hpp"

namespace pt::metal {

struct PackedScene {
    PtSceneInfo info{};
    double bvh_build_ms{}; // Host-only measurement, never uploaded.
    std::vector<PtPrimitive> primitives;
    std::vector<PtNode> nodes;
    std::vector<std::uint32_t> indices;
    std::vector<PtMaterial> materials;
    std::vector<PtLight> lights;
};

struct GpuScene {
    PtSceneInfo layout{};
    id<MTLBuffer> info, primitives, nodes, indices, materials, lights;
};

PackedScene pack_scene(const Scene& scene, Accel tree = Accel::Sah);
void validate_scene(const PackedScene& scene);
GpuScene upload_scene(const Context& context, const PackedScene& scene);
void bind_scene(id<MTLComputeCommandEncoder> encoder, const GpuScene& scene);

} // namespace pt::metal
