#pragma once

#include "pt/math.hpp"

#include <cstddef>
#include <cstdint>
#include <limits>
#include <span>
#include <vector>

namespace pt {

struct Ray {
    Vec3 origin, direction;
};

struct Camera {
    Vec3 eye, target, up;
    double fovY;
    Ray ray(double u, double v, double aspect) const;
};

struct Primitive {
    enum class Kind { Sphere, Triangle };
    Kind kind;
    Vec3 a, b, c; // Sphere center in a, or triangle vertices in winding order.
    double radius{};
    int material{};

    static Primitive sphere(Vec3 center, double radius, int material);
    static Primitive triangle(Vec3 a, Vec3 b, Vec3 c, int material);
};

struct Hit {
    double t{};
    Vec3 position{}, normal{};
    bool frontFace{};
    int primitive{-1}, material{-1};
    Vec3 error{};
};

Ray spawnRay(const Hit&, Vec3 direction);
bool shadowSegment(const Hit& from, Vec3 target, Vec3 targetNormal, Ray& ray, double& tMax);

struct TraceStats {
    std::uint64_t nodes{}, primitives{};
};

// Primitive queries use open endpoints. A tied nearest result chooses the lower index.
bool intersectPrimitive(const Primitive&, int index, const Ray&, double tMin, double tMax, Hit&);
bool bruteClosest(const std::vector<Primitive>&, const Ray&, double tMin, double tMax,
                  Hit&, TraceStats&);
bool bruteAny(const std::vector<Primitive>&, const Ray&, double tMin, double tMax, TraceStats&);

enum class Accel { Brute, Equal, Sah };

struct Aabb {
    static constexpr double infinity = std::numeric_limits<double>::infinity();
    Vec3 low{infinity, infinity, infinity}, high{-infinity, -infinity, -infinity};
    void include(Vec3);
    void include(const Aabb&);
    bool intersects(const Ray&, double tMin, double tMax, double& entry) const;
};

// The primitive vector must outlive this index and must remain immutable.
class Intersector {
public:
    Intersector(const std::vector<Primitive>& primitives, Accel mode);
    bool closest(const Ray&, double tMin, double tMax, Hit&, TraceStats&) const;
    bool any(const Ray&, double tMin, double tMax, TraceStats&) const;
    double buildMilliseconds() const { return buildMs_; }
    std::size_t memoryBytes() const;

    struct Node {
        Aabb bounds;
        int left{-1}, right{-1};
        int begin{}, count{};
    };
    // Views of the completed immutable tree, valid for the lifetime of this index.
    std::span<const Node> nodes() const { return nodes_; }
    std::span<const int> indices() const { return indices_; }

private:
    int build(int begin, int end, unsigned depth, const std::vector<Aabb>& bounds,
              const std::vector<Vec3>& centers);
    bool trace(const Ray&, double tMin, double tMax, Hit* result, TraceStats&) const;
    const std::vector<Primitive>* primitives_;
    Accel mode_;
    std::vector<int> indices_;
    std::vector<Node> nodes_;
    double buildMs_{};
};

} // namespace pt
