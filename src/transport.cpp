#include "pt/transport.hpp"

#include <limits>
#include <stdexcept>
#include <string>

namespace pt {
namespace {
void checkFinite(Vec3 value, uint64_t pixel, uint64_t sample, int bounce, const char* quantity) {
    if (!finite(value)) {
        throw std::runtime_error(std::string("non-finite ") + quantity + " at pixel " +
            std::to_string(pixel) + ", sample " + std::to_string(sample) + ", bounce " + std::to_string(bounce));
    }
}
}

Vec3 radiance(const Scene& scene, const Intersector* accel, const Ray& primary, uint64_t pixel,
              uint64_t sample, uint64_t seed, int maxDepth, Integrator integrator, PathStats& stats) {
    Vec3 result{}, beta{1,1,1};
    Ray ray = primary;
    for (int bounce=0; ; ++bounce) {
        Hit hit{};
        const bool found = accel ? accel->closest(ray,0,std::numeric_limits<double>::infinity(),hit,stats.trace) : bruteClosest(scene.primitives,ray,0,std::numeric_limits<double>::infinity(),hit,stats.trace);
        if (!found) {
            if (integrator == Integrator::Bsdf) result = result + beta * scene.environment;
            checkFinite(result,pixel,sample,bounce,"environment radiance");
            break;
        }
        const auto& mat = scene.materials.at(hit.material);
        const Vec3 n = hit.frontFace ? hit.normal : -hit.normal;
        if (integrator == Integrator::Normal) return (hit.normal + Vec3{1,1,1}) * 0.5;
        if (integrator == Integrator::Depth) return Vec3{1,1,1} / (1 + hit.t);
        if (integrator == Integrator::Albedo) return mat.color;
        if (hit.frontFace) result = result + beta * mat.emission;
        checkFinite(result,pixel,sample,bounce,"emitted radiance");
        if (maxComponent(mat.color) == 0) break;
        if (bounce >= maxDepth) { ++stats.depthLimits; break; }
        const uint32_t base = 2 + static_cast<uint32_t>(bounce) * 8;
        const auto random = [&](uint32_t d) { return sample1D(pixel,sample,base+d,seed); };
        const auto next = sampleBsdf(mat,n,hit.frontFace,-ray.direction,random(3),random(4),random(5));
        if (!next.valid) break;
        beta = beta * next.weight;
        checkFinite(beta,pixel,sample,bounce,"throughput");
        ray = spawnRay(hit,next.wi);
    }
    checkFinite(result,pixel,sample,maxDepth,"radiance");
    return result;
}
}
