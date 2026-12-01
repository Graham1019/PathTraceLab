#include "pt/transport.hpp"

#include <algorithm>
#include <cmath>
#include <numbers>

namespace pt {
namespace {
constexpr double pi = std::numbers::pi_v<double>;

Vec3 fromLocal(Vec3 normal, Vec3 local) {
    const Vec3 axis = std::abs(normal.z) < 0.9 ? Vec3{0,0,1} : Vec3{0,1,0};
    const Vec3 tangent = normalized(cross(axis,normal));
    const Vec3 bitangent = cross(normal,tangent);
    return tangent*local.x + bitangent*local.y + normal*local.z;
}
}

Vec3 evaluateBsdf(const Material& m, Vec3 n, Vec3 wo, Vec3 wi) {
    if (dot(n,wo) <= 0 || dot(n,wi) <= 0) return {};
    return m.color / pi;
}

double pdfBsdf(const Material&, Vec3 n, Vec3 wo, Vec3 wi) {
    if (dot(n,wo) <= 0) return 0;
    return std::max(0.,dot(n,wi)) / pi;
}

BsdfSample sampleBsdf(const Material& m, Vec3 n, bool, Vec3 wo, double u, double v, double) {
    const double r = std::sqrt(u), phi = 2*pi*v;
    const Vec3 wi = normalized(fromLocal(n, {r*std::cos(phi),r*std::sin(phi),std::sqrt(1-u)}));
    const double p = pdfBsdf(m,n,wo,wi);
    if (p == 0) return {};
    return {wi, evaluateBsdf(m,n,wo,wi) * (std::abs(dot(n,wi))/p), p, true};
}
}
