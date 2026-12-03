#include "pt/geometry.hpp"

#include <algorithm>
#include <cmath>
#include <limits>
#include <numbers>
#include <stdexcept>

namespace pt {
namespace {

Vec3 absComponents(Vec3 p) {
    return {std::abs(p.x), std::abs(p.y), std::abs(p.z)};
}

constexpr double roundingAllowance = 12 * std::numeric_limits<double>::epsilon();

Vec3 offsetPoint(Vec3 p, Vec3 error, Vec3 normal, Vec3 direction) {
    const double distance = dot(absComponents(normal), error);
    const Vec3 side = dot(direction, normal) < 0 ? -normal : normal;
    Vec3 shifted = p + side * distance;
    for (int i = 0; i < 3; ++i) {
        if (side[i] != 0)
            shifted[i] = std::nextafter(shifted[i], std::copysign(Aabb::infinity, side[i]));
    }
    return shifted;
}

bool sphereHit(const Primitive& sphere, const Ray& ray, double tMin, double tMax, Hit& hit) {
    const Vec3 oc = ray.origin - sphere.a;
    const double a = dot(ray.direction, ray.direction);
    if (!(a > 0)) return false;

    // Distance of the center to the ray line avoids subtracting two large squared distances.
    const Vec3 perpendicular = cross(oc, ray.direction);
    const double height2 = sphere.radius * sphere.radius - dot(perpendicular, perpendicular) / a;
    if (height2 < 0) return false;
    const double b = dot(oc, ray.direction);
    double first = -b / a, second = first;
    if (height2 > 0) {
        const double q = -b - std::copysign(std::sqrt(a * height2), b);
        if (q != 0) {
            const double ocLength = length(oc);
            const double c = (ocLength - sphere.radius) * (ocLength + sphere.radius);
            first = q / a;
            second = c / q;
            if (first > second) std::swap(first, second);
        }
    }
    double t = first;
    if (!(t > tMin && t < tMax)) t = second;
    if (!(t > tMin && t < tMax)) return false;

    hit.t = t;
    const Vec3 local{std::fma(t, ray.direction.x, oc.x),
                     std::fma(t, ray.direction.y, oc.y),
                     std::fma(t, ray.direction.z, oc.z)};
    hit.normal = normalized(local);
    const Vec3 radial = hit.normal * sphere.radius;
    hit.position = sphere.a + radial;
    hit.error = (absComponents(sphere.a) + absComponents(radial)) * roundingAllowance;
    return true;
}

bool triangleHit(const Primitive& triangle, const Ray& ray, double tMin, double tMax, Hit& hit) {
    // Project along the dominant ray axis and shear so the ray is at (0,0).
    // Neighboring triangles evaluate the same edge from the same two projected vertices.
    const Vec3 direction = absComponents(ray.direction);
    int z = direction.y > direction.x ? 1 : 0;
    if (direction.z > direction[z]) z = 2;
    if (ray.direction[z] == 0) return false;
    int x = (z + 1) % 3, y = (z + 2) % 3;
    if (ray.direction[z] < 0) std::swap(x, y);
    const double sx = ray.direction[x] / ray.direction[z];
    const double sy = ray.direction[y] / ray.direction[z];
    auto project = [&](Vec3 p) {
        p = p - ray.origin;
        return Vec3{p[x] - sx * p[z], p[y] - sy * p[z], 0};
    };
    const Vec3 a = project(triangle.a), b = project(triangle.b), c = project(triangle.c);
    // Explicitly round both products before subtraction to keep reversed edges antisymmetric.
    auto edge = [](Vec3 p, Vec3 q) {
        volatile double left = p.x * q.y;
        volatile double right = p.y * q.x;
        return left - right;
    };
    const double wa = edge(b, c), wb = edge(c, a), wc = edge(a, b);
    if (std::min({wa, wb, wc}) < 0 && std::max({wa, wb, wc}) > 0) return false;
    const double sum = wa + wb + wc;
    if (sum == 0) return false;
    const double u = wa / sum, v = wb / sum, w = wc / sum;
    const Vec3 normal = cross(triangle.b - triangle.a, triangle.c - triangle.a);
    const double denominator = dot(normal, ray.direction);
    if (denominator == 0) return false;
    // A weighted sum of projected ray depths can cancel to a positive self-hit even
    // for a ray leaving an exact coordinate plane. Solve t against the plane directly.
    const double t = dot(normal, triangle.a - ray.origin) / denominator;
    if (!(t > tMin && t < tMax)) return false;
    hit.t = t;
    hit.position = triangle.a * u + triangle.b * v + triangle.c * w;
    hit.normal = normalized(normal);
    hit.error = (absComponents(triangle.a * u) + absComponents(triangle.b * v)
                 + absComponents(triangle.c * w)) * roundingAllowance;
    return true;
}

} // namespace

Primitive Primitive::sphere(Vec3 center, double radius, int material) {
    if (!finite(center) || !std::isfinite(radius) || radius <= 0)
        throw std::invalid_argument("sphere requires finite center and positive finite radius");
    return {Kind::Sphere, center, {}, {}, radius, material};
}

Primitive Primitive::triangle(Vec3 a, Vec3 b, Vec3 c, int material) {
    if (!finite(a) || !finite(b) || !finite(c))
        throw std::invalid_argument("triangle vertices must be finite");
    return {Kind::Triangle, a, b, c, 0, material};
}

Ray Camera::ray(double u, double v, double aspect) const {
    if (!(aspect > 0 && std::isfinite(aspect) && fovY > 0 && fovY < 180))
        throw std::invalid_argument("camera requires positive aspect and a vertical FOV in (0,180)");
    const Vec3 forward = normalized(target - eye);
    const Vec3 right = normalized(cross(forward, up));
    const Vec3 vertical = cross(right, forward);
    const double halfHeight = std::tan(fovY * std::numbers::pi / 360.0);
    return {eye, normalized(forward + right * ((2*u-1) * halfHeight * aspect)
                           + vertical * ((1-2*v) * halfHeight))};
}

Ray spawnRay(const Hit& hit, Vec3 direction) {
    return {offsetPoint(hit.position, hit.error, hit.normal, direction), direction};
}

bool shadowSegment(const Hit& from, Vec3 target, Vec3 targetNormal, Ray& ray, double& tMax) {
    const Vec3 to = target - from.position;
    const Vec3 start = offsetPoint(from.position, from.error, from.normal, to);
    const Vec3 end = offsetPoint(target, absComponents(target) * roundingAllowance, targetNormal, -to);
    const Vec3 segment = end - start;
    const double distance = length(segment);
    if (!(distance > 0 && std::isfinite(distance) && dot(segment, to) > 0)) return false;
    // Parametrize the visibility segment directly so the endpoint has t = 1 at every scale.
    ray = {start, segment};
    tMax = std::nextafter(1.0, 0.0);
    return true;
}

bool intersectPrimitive(const Primitive& primitive, int index, const Ray& ray,
                        double tMin, double tMax, Hit& hit) {
    const bool found = primitive.kind == Primitive::Kind::Sphere
        ? sphereHit(primitive, ray, tMin, tMax, hit)
        : triangleHit(primitive, ray, tMin, tMax, hit);
    if (found) {
        hit.material = primitive.material;
        hit.primitive = index;
        hit.frontFace = dot(ray.direction, hit.normal) < 0;
    }
    return found;
}

bool bruteClosest(const std::vector<Primitive>& primitives, const Ray& ray, double tMin,
                  double tMax, Hit& hit, TraceStats& stats) {
    bool found = false;
    for (std::size_t i = 0; i < primitives.size(); ++i) {
        ++stats.primitives;
        if (intersectPrimitive(primitives[i], static_cast<int>(i), ray, tMin, tMax, hit)) {
            found = true;
            tMax = hit.t;
        }
    }
    return found;
}

bool bruteAny(const std::vector<Primitive>& primitives, const Ray& ray, double tMin,
              double tMax, TraceStats& stats) {
    Hit temporary;
    for (std::size_t i = 0; i < primitives.size(); ++i) {
        ++stats.primitives;
        if (intersectPrimitive(primitives[i], static_cast<int>(i), ray, tMin, tMax, temporary))
            return true;
    }
    return false;
}

} // namespace pt
