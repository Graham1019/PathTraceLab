#include "scene_gpu.hpp"

#include <algorithm>
#include <cmath>
#include <limits>
#include <numbers>
#include <stdexcept>

namespace pt::metal {
namespace {
using U32 = std::uint32_t;
constexpr U32 no_child = std::numeric_limits<U32>::max();
constexpr U32 stack_capacity = 61;

void require(bool condition, const char* error) {
    if (!condition) throw std::invalid_argument(error);
}

U32 count32(std::size_t count) {
    require(count < no_child, "scene count exceeds uint32 range");
    return static_cast<U32>(count);
}

float scalar(double value) {
    require(std::isfinite(value) && std::abs(value) <= std::numeric_limits<float>::max(),
            "scene value outside finite float range");
    return static_cast<float>(value);
}

PtF4 packed(Vec3 value, double w = 0) {
    return {scalar(value.x), scalar(value.y), scalar(value.z), scalar(w)};
}

Vec3 xyz(PtF4 v) { return {v.x, v.y, v.z}; }
bool finite4(PtF4 v) { return finite(xyz(v)) && std::isfinite(v.w); }

Aabb primitive_bounds(const PtPrimitive& p) {
    Aabb bounds;
    if (p.meta.x == 0) {
        const Vec3 r{p.a.w, p.a.w, p.a.w};
        bounds.include(xyz(p.a) - r);
        bounds.include(xyz(p.a) + r);
    } else {
        bounds.include(xyz(p.a));
        bounds.include(xyz(p.b));
        bounds.include(xyz(p.c));
    }
    return bounds;
}

Aabb node_bounds(const PtNode& n) { return {xyz(n.low), xyz(n.high)}; }

bool contains(const Aabb& outer, const Aabb& inner) {
    for (int k = 0; k < 3; ++k) {
        if (!(outer.low[k] <= inner.low[k] && inner.high[k] <= outer.high[k])) return false;
    }
    return true;
}

float outward(double x, bool high) {
    const float result = std::nextafter(scalar(x), high ? INFINITY : -INFINITY);
    require(std::isfinite(result), "scene bounds outside finite float range");
    return result;
}

PtF4 rounded_corner(Vec3 v, bool high) {
    return {outward(v.x, high), outward(v.y, high), outward(v.z, high), 0};
}

void pack_tree(const Scene& source, PackedScene& out, Accel tree_mode) {
    const Intersector tree(source.primitives, tree_mode);
    out.bvh_build_ms = tree.buildMilliseconds();
    const auto nodes = tree.nodes();
    const auto indices = tree.indices();
    out.indices.assign(indices.begin(), indices.end());
    out.nodes.resize(nodes.size());
    std::vector<U32> depths(nodes.size());
    // The existing builder emits parent-first preorder. Child nodes already
    // have their conservative packed bounds when their parent is processed here.
    for (std::size_t i = nodes.size(); i-- > 0;) {
        const auto& n = nodes[i];
        PtNode& result = out.nodes[i];
        Aabb bounds = n.bounds;
        if (n.count > 0) {
            for (int j = 0; j < n.count; ++j)
                bounds.include(primitive_bounds(out.primitives[indices[n.begin + j]]));
            result.low = rounded_corner(bounds.low, false);
            result.high = rounded_corner(bounds.high, true);
            result.meta = {no_child, no_child, static_cast<U32>(n.begin), static_cast<U32>(n.count)};
        } else {
            bounds.include(node_bounds(out.nodes[n.left]));
            bounds.include(node_bounds(out.nodes[n.right]));
            // The children enclose every leaf and its quantized geometry. Their
            // float corners are exact doubles and survive the conversion back.
            result.low = packed(bounds.low);
            result.high = packed(bounds.high);
            result.meta = {static_cast<U32>(n.left), static_cast<U32>(n.right), static_cast<U32>(n.begin), 0};
            depths[i] = 1 + std::max(depths[n.left], depths[n.right]);
        }
    }
    out.info.extra.y = depths.empty() ? 0 : depths.front();
}

void validate_tree(const PackedScene& s) {
    require(s.indices.size() == s.primitives.size() && s.nodes.empty() == s.primitives.empty(),
            "scene BVH shape mismatch");
    std::vector<bool> visited_nodes(s.nodes.size()), visited_primitives(s.primitives.size());
    U32 max_depth = 0;
    auto visit = [&](auto&& self, U32 node_id, U32 depth) -> void {
        require(depth < stack_capacity, "scene BVH exceeds stack capacity");
        require(node_id < s.nodes.size() && !visited_nodes[node_id], "scene invalid BVH child");
        visited_nodes[node_id] = true;
        max_depth = std::max(depth, max_depth);
        const PtNode& n = s.nodes[node_id];
        const auto box = node_bounds(n);
        require(finite4(n.low) && finite4(n.high) && n.low.x <= n.high.x &&
                n.low.y <= n.high.y && n.low.z <= n.high.z, "scene invalid BVH bounds");
        if (n.meta.w) {
            require(n.meta.x == no_child && n.meta.y == no_child, "scene invalid BVH leaf children");
            require(n.meta.z <= s.indices.size() && n.meta.w <= s.indices.size() - n.meta.z,
                    "scene BVH leaf range out of bounds");
            for (U32 j = 0; j < n.meta.w; ++j) {
                const U32 id = s.indices[n.meta.z + j];
                require(id < s.primitives.size(), "scene primitive index out of range");
                require(!visited_primitives[id], "scene duplicate leaf primitive");
                visited_primitives[id] = true;
                require(contains(box, primitive_bounds(s.primitives[id])), "scene BVH leaf excludes packed geometry");
            }
        } else {
            for (U32 child : {n.meta.x, n.meta.y}) {
                self(self, child, depth + 1);
                require(contains(box, node_bounds(s.nodes[child])), "scene BVH parent excludes child");
            }
        }
    };
    if (!s.nodes.empty()) visit(visit, 0, 0);
    require(std::find(visited_nodes.begin(), visited_nodes.end(), false) == visited_nodes.end() &&
            std::find(visited_primitives.begin(), visited_primitives.end(), false) == visited_primitives.end(),
            "scene unreachable BVH node or primitive");
    require(max_depth == s.info.extra.y && s.info.extra.z == stack_capacity, "scene BVH stack bound mismatch");
}

template <typename T>
id<MTLBuffer> copy_buffer(id<MTLDevice> device, const T* data, std::size_t count, NSString* label) {
    // Even an empty array has a valid typed binding. Its logical length stays
    // zero in info and shader loops cannot legally read the placeholder.
    const T placeholder{};
    const std::size_t allocation = std::max<std::size_t>(count, 1);
    if (allocation > device.maxBufferLength / sizeof(T))
        throw std::length_error("scene upload exceeds Metal maximum buffer length");
    auto buffer = [device newBufferWithBytes:(count ? data : &placeholder) length:allocation * sizeof(T)
        options:MTLResourceStorageModeShared | MTLResourceHazardTrackingModeTracked];
    if (!buffer) throw std::runtime_error("cannot allocate Metal scene buffer");
    buffer.label = label;
    return buffer;
}
} // namespace

PackedScene pack_scene(const Scene& source, Accel tree_mode) {
    PackedScene s;
    require(source.primitives.size() <= static_cast<std::size_t>(std::numeric_limits<int>::max()) / 2,
            "scene exceeds CPU BVH index range");
    const Camera& camera = source.camera;
    require(camera.fovY > 0 && camera.fovY < 180, "scene invalid camera FOV");
    const Vec3 forward = normalized(camera.target - camera.eye);
    const Vec3 right = normalized(cross(forward, camera.up));
    s.info.environment = packed(source.environment);
    s.info.eye = packed(camera.eye);
    s.info.forward = packed(forward, std::tan(camera.fovY * std::numbers::pi / 360));
    s.info.right = packed(right);
    s.info.up = packed(cross(right, forward));
    s.info.counts.x = count32(source.primitives.size());
    s.info.counts.w = count32(source.materials.size());
    s.info.extra.x = count32(source.lights.size());
    s.info.extra.z = stack_capacity;
    s.primitives.reserve(source.primitives.size());
    for (const auto& p : source.primitives) {
        const bool sphere = p.kind == Primitive::Kind::Sphere;
        require(sphere || p.kind == Primitive::Kind::Triangle, "scene invalid primitive kind");
        require(p.material >= 0 && static_cast<U32>(p.material) < s.info.counts.w, "scene invalid material index");
        PtPrimitive primitive{packed(p.a, sphere ? p.radius : 0), packed(p.b), packed(p.c),
                              {sphere ? 0u : 1u, static_cast<U32>(p.material), 0, 0}};
        require(!sphere || primitive.a.w > 0, "scene invalid packed sphere radius");
        s.primitives.push_back(primitive);
    }
    s.materials.reserve(source.materials.size());
    for (const auto& m : source.materials) {
        PtF4 color = packed(m.color, m.roughness);
        // A double just below the CPU's delta cutoff can round exactly onto the
        // continuous GPU lobe. Preserve the event measure at that single boundary.
        if (m.type == MaterialType::Metal && isDelta(m) && color.w == 0.02f)
            color.w = std::nextafter(color.w, 0.0f);
        s.materials.push_back({color, packed(m.emission, m.ior),
                               {static_cast<U32>(m.type), 0, 0, 0}});
    }
    s.lights.reserve(source.lights.size());
    for (const auto& l : source.lights) {
        s.lights.push_back({packed(l.origin, l.area), packed(l.u), packed(l.v), packed(l.normal),
                            {static_cast<U32>(l.firstPrimitive), static_cast<U32>(l.material), 0, 0}});
    }
    pack_tree(source, s, tree_mode);
    s.info.counts.y = count32(s.nodes.size());
    s.info.counts.z = count32(s.indices.size());
    return s;
}

void validate_scene(const PackedScene& s) {
    const auto& info = s.info;
    require(info.counts.x == s.primitives.size() && info.counts.y == s.nodes.size() &&
            info.counts.z == s.indices.size() && info.counts.w == s.materials.size() &&
            info.extra.x == s.lights.size(), "scene count mismatch");
    require(finite4(info.environment) && finite4(info.eye) && finite4(info.forward) &&
            finite4(info.right) && finite4(info.up) && info.forward.w > 0, "scene invalid camera or environment");
    for (const auto& p : s.primitives) {
        require(p.meta.x <= 1 && p.meta.y < s.materials.size(), "scene invalid primitive metadata");
        require(finite4(p.a) && finite4(p.b) && finite4(p.c) && (p.meta.x || p.a.w > 0),
                "scene invalid packed primitive");
    }
    for (const auto& m : s.materials)
        require(m.meta.x <= 2 && finite4(m.color) && finite4(m.emission) &&
                m.color.w >= 0 && m.color.w <= 1 && m.emission.w > 0, "scene invalid packed material");
    for (const auto& l : s.lights) {
        require(l.meta.x < s.primitives.size() && s.primitives.size() - l.meta.x >= 2 &&
                l.meta.y < s.materials.size(), "scene invalid rectangle light index");
        require(s.primitives[l.meta.x].meta.x == 1 && s.primitives[l.meta.x + 1].meta.x == 1 &&
                s.primitives[l.meta.x].meta.y == l.meta.y && s.primitives[l.meta.x + 1].meta.y == l.meta.y,
                "scene invalid rectangle light primitives");
        require(finite4(l.origin) && finite4(l.u) && finite4(l.v) && finite4(l.normal) &&
                l.origin.w > 0, "scene invalid packed rectangle light");
    }
    validate_tree(s);
}

GpuScene upload_scene(const Context& ctx, const PackedScene& s) {
    validate_scene(s);
    GpuScene gpu{};
    const auto device = ctx.device;
    gpu.layout = s.info;
    gpu.info = copy_buffer(device, &s.info, 1, @"Scene header and camera");
    gpu.primitives = copy_buffer(device, s.primitives.data(), s.primitives.size(), @"Sphere and triangle records");
    gpu.nodes = copy_buffer(device, s.nodes.data(), s.nodes.size(), @"Packed SAH nodes");
    gpu.indices = copy_buffer(device, s.indices.data(), s.indices.size(), @"BVH primitive indices");
    gpu.materials = copy_buffer(device, s.materials.data(), s.materials.size(), @"Scene materials");
    gpu.lights = copy_buffer(device, s.lights.data(), s.lights.size(), @"Rectangle lights");
    return gpu;
}

void bind_scene(id<MTLComputeCommandEncoder> encoder, const GpuScene& scene) {
    id<MTLBuffer> __unsafe_unretained buffers[] = {
        scene.info, scene.primitives, scene.nodes, scene.indices, scene.materials, scene.lights
    };
    const auto& c = scene.layout.counts;
    const std::size_t lengths[] = {sizeof(PtSceneInfo), c.x * sizeof(PtPrimitive), c.y * sizeof(PtNode),
                                   c.z * sizeof(U32), c.w * sizeof(PtMaterial), scene.layout.extra.x * sizeof(PtLight)};
    const NSUInteger offsets[6]{};
    for (std::size_t i = 0; i < 6; ++i)
        require(buffers[i] && buffers[i].length >= lengths[i], "scene buffer is truncated or missing");
    require(encoder != nil, "scene missing compute encoder");
    [encoder setBuffers:buffers offsets:offsets withRange:NSMakeRange(0, 6)];
}

} // namespace pt::metal
