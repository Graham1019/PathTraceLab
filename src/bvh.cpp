#include "pt/geometry.hpp"

#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <numeric>
#include <stdexcept>

namespace pt {
namespace {
constexpr int binCount = 12;
constexpr int leafSize = 4;
constexpr unsigned deepestLeaf = 60;

Aabb boundsOf(const Primitive& p) {
    Aabb bounds;
    if (p.kind == Primitive::Kind::Sphere) {
        const Vec3 r{p.radius,p.radius,p.radius};
        bounds.include(p.a - r);
        bounds.include(p.a + r);
    } else {
        bounds.include(p.a);
        bounds.include(p.b);
        bounds.include(p.c);
    }
    for (int axis = 0; axis < 3; ++axis) {
        bounds.low[axis] = std::nextafter(bounds.low[axis], -Aabb::infinity);
        bounds.high[axis] = std::nextafter(bounds.high[axis], Aabb::infinity);
    }
    return bounds;
}

double surfaceArea(const Aabb& b) {
    Vec3 extent = b.high - b.low;
    if (extent.x < 0 || extent.y < 0 || extent.z < 0) return 0;
    return 2 * (extent.x*extent.y + extent.x*extent.z + extent.y*extent.z);
}

int binFor(double value, double low, double extent) {
    return std::clamp(static_cast<int>(((value - low) / extent) * binCount), 0, binCount-1);
}

struct Split {
    int axis{-1}, bin{};
    double cost{Aabb::infinity};
};

Split sahSplit(const Aabb& centroids, const std::vector<int>& indices, int begin, int end,
               const std::vector<Aabb>& bounds, const std::vector<Vec3>& centers) {
    Split best;
    for (int axis = 0; axis < 3; ++axis) {
        const double low = centroids.low[axis], extent = centroids.high[axis] - low;
        if (!(extent > 0)) continue;
        struct Bin { int count{}; Aabb bounds; };
        std::array<Bin,binCount> bins{};
        for (int i = begin; i < end; ++i) {
            const int primitive = indices[i];
            auto& bin = bins[binFor(centers[primitive][axis], low, extent)];
            ++bin.count;
            bin.bounds.include(bounds[primitive]);
        }
        std::array<double,binCount - 1> leftCost{};
        std::array<int,binCount - 1> leftCount{};
        Aabb left, right;
        int count = 0;
        for (int i = 0; i < binCount-1; ++i) {
            left.include(bins[i].bounds);
            count += bins[i].count;
            leftCost[i] = count * surfaceArea(left);
            leftCount[i] = count;
        }
        count = 0;
        for (int i = binCount-1; i > 0; --i) {
            right.include(bins[i].bounds);
            count += bins[i].count;
            if (count == 0 || leftCount[i-1] == 0) continue;
            const double cost = leftCost[i-1] + count * surfaceArea(right);
            if (cost < best.cost) best = {axis,i-1,cost};
        }
    }
    return best;
}
} // namespace

void Aabb::include(Vec3 p) {
    for (int axis = 0; axis < 3; ++axis) {
        low[axis] = std::min(low[axis],p[axis]);
        high[axis] = std::max(high[axis],p[axis]);
    }
}

void Aabb::include(const Aabb& b) {
    for (int axis = 0; axis < 3; ++axis) {
        low[axis] = std::min(low[axis],b.low[axis]);
        high[axis] = std::max(high[axis],b.high[axis]);
    }
}

bool Aabb::intersects(const Ray& ray, double tMin, double tMax, double& entry) const {
    for (int axis = 0; axis < 3; ++axis) {
        if (low[axis] > high[axis]) return false;
        if (ray.direction[axis] == 0) {
            if (ray.origin[axis] < low[axis] || ray.origin[axis] > high[axis]) return false;
            continue;
        }
        double a = (low[axis] - ray.origin[axis]) / ray.direction[axis];
        double b = (high[axis] - ray.origin[axis]) / ray.direction[axis];
        if (a > b) std::swap(a,b);
        // Keep zero-width/grazing slabs. Outward rounding permits harmless extra node visits.
        tMin = std::max(tMin,std::nextafter(a,-infinity));
        tMax = std::min(tMax,std::nextafter(b,infinity));
        if (tMin > tMax) return false;
    }
    entry = tMin;
    return tMin <= tMax;
}

Intersector::Intersector(const std::vector<Primitive>& primitives, Accel mode)
    : primitives_(&primitives), mode_(mode) {
    const auto start = std::chrono::steady_clock::now();
    if (!primitives.empty() && mode != Accel::Brute) {
        if (primitives.size() > static_cast<std::size_t>(std::numeric_limits<int>::max()) / 2)
            throw std::length_error("BVH node indices exceed representable range");
        std::vector<Aabb> bounds;
        std::vector<Vec3> centers;
        bounds.reserve(primitives.size());
        centers.reserve(primitives.size());
        for (const auto& primitive : primitives) {
            const Aabb b = boundsOf(primitive);
            centers.push_back(b.low*0.5 + b.high*0.5);
            bounds.push_back(b);
        }
        indices_.resize(primitives.size());
        std::iota(indices_.begin(), indices_.end(), 0);
        build(0, static_cast<int>(indices_.size()), 0, bounds, centers);
    }
    buildMs_ = std::chrono::duration<double,std::milli>(std::chrono::steady_clock::now()-start).count();
}

int Intersector::build(int begin, int end, unsigned depth, const std::vector<Aabb>& bounds,
                       const std::vector<Vec3>& centers) {
    const int index = static_cast<int>(nodes_.size());
    Aabb treeBounds, centroidBounds;
    for (int i = begin; i < end; ++i) {
        treeBounds.include(bounds[indices_[i]]);
        centroidBounds.include(centers[indices_[i]]);
    }
    nodes_.push_back({treeBounds,-1,-1,begin,end-begin});
    if (end-begin <= leafSize || depth >= deepestLeaf) return index;

    int middle = begin;
    if (mode_ == Accel::Sah) {
        const Split split = sahSplit(centroidBounds,indices_,begin,end,bounds,centers);
        if (split.axis >= 0) {
            const double parentArea = surfaceArea(treeBounds);
            if (parentArea + split.cost >= (end-begin) * parentArea) return index;
            const double low = centroidBounds.low[split.axis];
            const double extent = centroidBounds.high[split.axis] - low;
            const auto cut = std::partition(indices_.begin()+begin, indices_.begin()+end,
                [&](int i) { return binFor(centers[i][split.axis],low,extent) <= split.bin; });
            middle = static_cast<int>(cut-indices_.begin());
        }
    }
    if (middle == begin || middle == end) {
        const Vec3 extent = centroidBounds.high - centroidBounds.low;
        int axis = extent.y > extent.x ? 1 : 0;
        if (extent.z > extent[axis]) axis = 2;
        middle = begin + (end-begin)/2;
        std::nth_element(indices_.begin()+begin, indices_.begin()+middle, indices_.begin()+end,
            [&](int a, int b) {
                const double x = centers[a][axis], y = centers[b][axis];
                return x == y ? a < b : x < y;
            });
    }
    const int left = build(begin,middle,depth+1,bounds,centers);
    const int right = build(middle,end,depth+1,bounds,centers);
    nodes_[index].left = left;
    nodes_[index].right = right;
    nodes_[index].count = 0;
    return index;
}

bool Intersector::trace(const Ray& ray, double tMin, double tMax, Hit* result, TraceStats& stats) const {
    if (nodes_.empty() || tMin >= tMax) return false;
    struct Pending { int node; double enter; };
    // Each split adds at most one deferred sibling. Root depth is zero, leaves are at depth <= 60.
    std::array<Pending,deepestLeaf+1> stack;
    int size = 0;
    double entry{};
    ++stats.nodes;
    if (!nodes_.front().bounds.intersects(ray,tMin,tMax,entry)) return false;
    stack[size++] = {0,entry};
    bool found = false;
    double limit = tMax;
    while (size > 0) {
        const Pending visit = stack[--size];
        if (visit.enter > limit) continue;
        const Node& node = nodes_[visit.node];
        if (node.count > 0) {
            for (int i = node.begin; i < node.begin+node.count; ++i) {
                const int id = indices_[i];
                Hit h;
                ++stats.primitives;
                if (!intersectPrimitive((*primitives_)[id],id,ray,tMin,limit,h)) continue;
                if (!result) return true;
                if (!found || h.t < result->t || (h.t == result->t && id < result->primitive)) {
                    found = true;
                    *result = h;
                    // Endpoints are open. Include exactly one previously found t for tie breaking.
                    limit = std::min(tMax,std::nextafter(h.t,Aabb::infinity));
                }
            }
            continue;
        }
        Pending children[2];
        int count = 0;
        for (int child : {node.left,node.right}) {
            ++stats.nodes;
            if (nodes_[child].bounds.intersects(ray,tMin,limit,entry))
                children[count++] = {child,entry};
        }
        if (count == 2 && children[0].enter < children[1].enter)
            std::swap(children[0],children[1]);
        for (int i = 0; i < count; ++i) stack[size++] = children[i];
    }
    return found;
}

bool Intersector::closest(const Ray& ray, double tMin, double tMax, Hit& hit, TraceStats& stats) const {
    if (mode_ == Accel::Brute) return bruteClosest(*primitives_,ray,tMin,tMax,hit,stats);
    return trace(ray,tMin,tMax,&hit,stats);
}

bool Intersector::any(const Ray& ray, double tMin, double tMax, TraceStats& stats) const {
    if (mode_ == Accel::Brute) return bruteAny(*primitives_,ray,tMin,tMax,stats);
    return trace(ray,tMin,tMax,nullptr,stats);
}

std::size_t Intersector::memoryBytes() const {
    return sizeof(*this) + indices_.capacity()*sizeof(int) + nodes_.capacity()*sizeof(Node);
}
} // namespace pt
