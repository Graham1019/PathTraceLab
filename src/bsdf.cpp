#include "pt/transport.hpp"

#include <algorithm>
#include <cmath>
#include <numbers>
#include <stdexcept>

namespace pt {
namespace {
constexpr double pi = std::numbers::pi_v<double>;
constexpr double minimumRoughness = 0.02;

Vec3 fromLocal(Vec3 normal, Vec3 local) {
    const Vec3 axis = std::abs(normal.z) < 0.9 ? Vec3{0,0,1} : Vec3{0,1,0};
    const Vec3 tangent = normalized(cross(axis,normal));
    const Vec3 bitangent = cross(normal,tangent);
    return tangent*local.x + bitangent*local.y + normal*local.z;
}

Vec3 schlick(Vec3 f0, double cosine) {
    const double x = std::clamp(1.0-cosine,0.,1.);
    return f0 + (Vec3{1,1,1}-f0) * (x*x*x*x*x);
}

double distribution(double nh, double alpha) {
    const double a2 = alpha*alpha;
    const double denom = (1-nh)*(1+nh) + nh*nh*a2;
    return a2 / (pi*denom*denom);
}

// Smith G1(c) / (2c), avoiding the cancelling cosines at grazing incidence.
double smithFactor(double cosine, double alpha) {
    const double c2 = cosine*cosine;
    return 1 / (cosine + std::sqrt(c2 + alpha*alpha*std::max(0.,1-c2)));
}

struct HalfVector { Vec3 normal; double cosOH; };

HalfVector halfway(Vec3 wo, Vec3 wi) {
    const Vec3 sum = wo+wi;
    const double len = std::hypot(sum.x,sum.y,sum.z);
    // For unit wi and wo, dot(wo,h) equals |wo+wi|/2. The latter
    // avoids subtracting nearly opposite tangential components at grazing.
    return {sum/len,len*0.5};
}

Vec3 reflect(Vec3 wo, Vec3 normal) {
    return normal*(2*dot(normal,wo))-wo;
}

BsdfSample sampleGlass(const Material& m, Vec3 n, bool frontFace, Vec3 wo, double component) {
    if (!(m.ior>0 && std::isfinite(m.ior))) throw std::invalid_argument("invalid dielectric IOR");
    const double cosI = std::clamp(dot(n,wo),0.,1.);
    const double etaI = frontFace ? 1. : m.ior;
    const double etaT = frontFace ? m.ior : 1.;
    const double f = dielectricFresnel(cosI,etaI,etaT);
    if (component < f) return {reflect(wo,n),{1,1,1},0,true,true,1};
    const double eta = etaI/etaT;
    const double sinT2 = eta*eta*std::max(0.,(1-cosI)*(1+cosI));
    const Vec3 wi = (n*cosI-wo)*eta - n*std::sqrt(std::max(0.,1-sinT2));
    return {normalized(wi),Vec3{1,1,1}*(eta*eta),0,true,true,1/(eta*eta)};
}
}

double dielectricFresnel(double cosThetaI, double etaI, double etaT) {
    if (etaI == etaT) return 0;
    const double c = std::clamp(cosThetaI,0.,1.);
    const double sinT2 = (etaI/etaT)*(etaI/etaT)*(1-c)*(1+c);
    if (sinT2 >= 1) return 1;
    const double t = std::sqrt(1-sinT2);
    const double rs = (etaI*c-etaT*t)/(etaI*c+etaT*t);
    const double rp = (etaT*c-etaI*t)/(etaT*c+etaI*t);
    return (rs*rs+rp*rp)*0.5;
}

bool isDelta(const Material& m) {
    return m.type == MaterialType::Glass || (m.type == MaterialType::Metal && m.roughness < minimumRoughness);
}

Vec3 evaluateBsdf(const Material& m, Vec3 n, Vec3 wo, Vec3 wi) {
    const double no = dot(n,wo), ni = dot(n,wi);
    if (no <= 0 || ni <= 0 || isDelta(m)) return {};
    if (m.type == MaterialType::Lambert) return m.color / pi;
    const auto h = halfway(wo,wi);
    const double alpha = m.roughness*m.roughness;
    const double nh = std::clamp(dot(n,h.normal),0.,1.);
    return schlick(m.color,h.cosOH) * (distribution(nh,alpha)*smithFactor(no,alpha)*smithFactor(ni,alpha));
}

double pdfBsdf(const Material& m, Vec3 n, Vec3 wo, Vec3 wi) {
    const double ni = dot(n,wi);
    if (dot(n,wo)<=0 || ni<=0 || isDelta(m)) return 0;
    if (m.type == MaterialType::Lambert) return ni / pi;
    const auto h = halfway(wo,wi);
    const double nh = std::clamp(dot(n,h.normal),0.,1.);
    return distribution(nh,m.roughness*m.roughness)*nh/(4*h.cosOH);
}

BsdfSample sampleBsdf(const Material& m, Vec3 n, bool frontFace, Vec3 wo, double u, double v, double component) {
    if (dot(n,wo) <= 0) return {};
    if (m.type == MaterialType::Glass) return sampleGlass(m,n,frontFace,wo,component);
    if (isDelta(m)) return {reflect(wo,n),schlick(m.color,dot(n,wo)),0,true,true,1};
    Vec3 wi;
    const double phi = 2*pi*v;
    if (m.type == MaterialType::Lambert) {
        const double r = std::sqrt(u);
        wi = normalized(fromLocal(n,{r*std::cos(phi),r*std::sin(phi),std::sqrt(1-u)}));
    } else {
        // Sample the full GGX normal distribution D(h) cos(theta_h); a reflected
        // direction under the surface is a zero contribution, with no resampling.
        const double alpha = m.roughness*m.roughness;
        const double tanTheta = alpha*std::sqrt(u/(1-u));
        const double cosine = 1/std::hypot(1.,tanTheta);
        const double sine = tanTheta*cosine;
        const Vec3 h = fromLocal(n,{sine*std::cos(phi),sine*std::sin(phi),cosine});
        if (dot(wo,h)<=0) return {};
        wi = normalized(reflect(wo,h));
    }
    const double p = pdfBsdf(m,n,wo,wi);
    if (p == 0) return {};
    return {wi, evaluateBsdf(m,n,wo,wi) * (std::abs(dot(n,wi))/p), p, true};
}
}
