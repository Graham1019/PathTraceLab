#include "pt/transport.hpp"

#include <algorithm>
#include <cmath>
#include <limits>
#include <stdexcept>
#include <string>

namespace pt {
namespace {
[[noreturn]] void pathError(const std::string& problem, uint64_t pixel, uint64_t sample, int bounce) {
    throw std::runtime_error(problem + " at pixel " + std::to_string(pixel) +
        ", sample " + std::to_string(sample) + ", bounce " + std::to_string(bounce));
}

void checkFinite(Vec3 value, uint64_t pixel, uint64_t sample, int bounce, const char* quantity) {
    if (!finite(value)) pathError(std::string("non-finite ") + quantity,pixel,sample,bounce);
}

double powerWeight(double p, double other) {
    if (p <= 0) return 0;
    // Divide first to avoid squaring large PDFs.
    const double ratio = other / p;
    return 1.0 / (1.0 + ratio * ratio);
}

// Conditional on the surface point, the rectangular emitters are chosen uniformly.
double lightPdf(const Scene& scene, const RectangleLight& light, Vec3 offset, Vec3 wi) {
    const double cosine = dot(light.normal,-wi);
    if (cosine <= 0) return 0;
    const double pmf = 1.0 / static_cast<double>(scene.lights.size());
    return pmf * dot(offset,offset) / (light.area * cosine);
}

const RectangleLight* emitterForHit(const Scene& scene, int primitive) {
    for (const auto& light : scene.lights)
        if (primitive == light.firstPrimitive || primitive == light.firstPrimitive+1) return &light;
    return nullptr;
}

Vec3 sampleDirect(const Scene& scene, const Intersector* accel, const Hit& hit, const Material& mat,
                  Vec3 n, Vec3 wo, double choose, double u, double v, Integrator integrator, TraceStats& stats) {
    const auto& light = scene.lights[static_cast<size_t>(choose * scene.lights.size())];
    const Vec3 target = light.origin + light.u*u + light.v*v;
    const Vec3 offset = target - hit.position;
    if (dot(offset,offset) == 0) return {};
    const Vec3 wi = normalized(offset);
    const double cosine = dot(n,wi);
    if (cosine <= 0) return {};
    const double pLight = lightPdf(scene,light,offset,wi);
    if (pLight <= 0) return {};
    Ray shadow{};
    double end{};
    if (!shadowSegment(hit,target,light.normal,shadow,end)) return {};
    const bool blocked = accel ? accel->any(shadow,0,end,stats) : bruteAny(scene.primitives,shadow,0,end,stats);
    if (blocked) return {};
    const double w = integrator == Integrator::Mis ? powerWeight(pLight,pdfBsdf(mat,n,wo,wi)) : 1.0;
    return evaluateBsdf(mat,n,wo,wi) * scene.materials[light.material].emission * (cosine*w/pLight);
}
}

Vec3 radiance(const Scene& scene, const Intersector* accel, const Ray& primary, uint64_t pixel,
              uint64_t sample, uint64_t seed, int maxDepth, Integrator integrator, PathStats& stats) {
    checkFinite(primary.origin,pixel,sample,0,"ray origin");
    checkFinite(primary.direction,pixel,sample,0,"ray direction");
    Vec3 result{}, beta{1,1,1}, previousPosition{};
    double previousPdf = 0;
    bool previousDelta = true;
    double etaScale = 1;
    Ray ray = primary;
    constexpr double infinity = std::numeric_limits<double>::infinity();
    for (int bounce=0; ; ++bounce) {
        Hit hit{};
        const bool found = accel ? accel->closest(ray,0,infinity,hit,stats.trace)
                                 : bruteClosest(scene.primitives,ray,0,infinity,hit,stats.trace);
        if (!found) {
            if (integrator == Integrator::Bsdf || integrator == Integrator::Nee || integrator == Integrator::Mis)
                result = result + beta * scene.environment;
            checkFinite(result,pixel,sample,bounce,"environment radiance");
            break;
        }
        const auto& mat = scene.materials.at(hit.material);
        if (mat.type == MaterialType::Metal && !(mat.roughness >= 0 && mat.roughness <= 1))
            pathError("metal roughness outside [0,1]",pixel,sample,bounce);
        if (mat.type == MaterialType::Glass && !(mat.ior > 0 && std::isfinite(mat.ior)))
            pathError("invalid dielectric IOR",pixel,sample,bounce);
        checkFinite(mat.color,pixel,sample,bounce,"material color");
        checkFinite(mat.emission,pixel,sample,bounce,"material emission");
        const Vec3 n = hit.frontFace ? hit.normal : -hit.normal;
        if (integrator == Integrator::Normal) return (hit.normal + Vec3{1,1,1}) * 0.5;
        if (integrator == Integrator::Depth) return Vec3{1,1,1} / (1 + hit.t);
        if (integrator == Integrator::Albedo) return mat.color;

        if (hit.frontFace && maxComponent(mat.emission) > 0) {
            double weight = 1;
            if (bounce > 0 && !previousDelta && integrator != Integrator::Bsdf) {
                if (const RectangleLight* light = emitterForHit(scene,hit.primitive)) {
                    const Vec3 offset = hit.position-previousPosition;
                    const double competingPdf = lightPdf(scene,*light,offset,normalized(offset));
                    weight = integrator == Integrator::Nee ? 0.0 : powerWeight(previousPdf,competingPdf);
                }
            }
            result = result + beta * mat.emission * weight;
            checkFinite(result,pixel,sample,bounce,"emitted radiance");
        }
        if (mat.type == MaterialType::Lambert && maxComponent(mat.color) == 0) break;
        if (bounce >= maxDepth) { ++stats.depthLimits; break; }
        const uint32_t base = 2 + static_cast<uint32_t>(bounce) * 8;
        const auto random = [&](uint32_t d) { return sample1D(pixel,sample,base+d,seed); };
        const Vec3 wo = -ray.direction;
        if (integrator != Integrator::Bsdf && !isDelta(mat) && !scene.lights.empty()) {
            result = result + beta * sampleDirect(scene,accel,hit,mat,n,wo,random(0),random(1),random(2),integrator,stats.trace);
            checkFinite(result,pixel,sample,bounce,"direct radiance");
        }
        const auto next = sampleBsdf(mat,n,hit.frontFace,wo,random(3),random(4),random(5));
        if (!next.valid) break;
        beta = beta * next.weight;
        checkFinite(beta,pixel,sample,bounce,"throughput");
        previousPosition = hit.position;
        previousPdf = next.pdf;
        previousDelta = next.delta;
        etaScale *= next.etaScale;
        if (bounce >= 3) {
            const double survival = std::clamp(maxComponent(beta)*etaScale,0.05,0.95);
            if (random(6) >= survival) break;
            beta = beta / survival;
        }
        ray = spawnRay(hit,next.wi);
    }
    return result;
}
}
