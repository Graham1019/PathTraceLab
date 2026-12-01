#pragma once
#include "pt/geometry.hpp"

#include <cstdint>
#include <string_view>
#include <vector>

namespace pt {

enum class Integrator { Bsdf, Nee, Mis, Albedo, Normal, Depth };

struct Material {
    Vec3 color{};
    Vec3 emission{};
};

struct RectangleLight {
    Vec3 origin, u, v;
    Vec3 normal;
    double area;
    int firstPrimitive;
    int material;
};

struct Scene {
    std::vector<Primitive> primitives;
    std::vector<Material> materials;
    std::vector<RectangleLight> lights;
    Camera camera{};
    Vec3 environment{};
};

struct PathStats {
    TraceStats trace{};
    uint64_t depthLimits{};
};

struct BsdfSample {
    Vec3 wi{};
    Vec3 weight{}; // f |n.wi| / pdf for a sampled continuous direction.
    double pdf{};
    bool valid{};
};

Vec3 evaluateBsdf(const Material&, Vec3 n, Vec3 wo, Vec3 wi);
double pdfBsdf(const Material&, Vec3 n, Vec3 wo, Vec3 wi);
BsdfSample sampleBsdf(const Material&, Vec3 n, bool frontFace, Vec3 wo, double u, double v, double component);

void addRectangleLight(Scene&, Vec3 origin, Vec3 u, Vec3 v, Vec3 emission);
Scene makeScene(std::string_view name);
class Intersector;
Vec3 radiance(const Scene&, const Intersector*, const Ray&, uint64_t pixel, uint64_t sample,
              uint64_t seed, int maxDepth, Integrator, PathStats&);

}
