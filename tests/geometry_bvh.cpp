#include "pt/geometry.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <iostream>
#include <random>
#include <stdexcept>

using namespace pt;
namespace {
void require(bool ok, const char* name) {
    if (!ok) throw std::runtime_error(name);
}
void slabs() {
    Aabb b;
    b.include(Vec3{-1,-1,0});
    b.include(Vec3{1,1,0});
    double entry{};
    require(b.intersects({{0,0,2},{0,0,-1}},0,10,entry) && std::abs(entry-2) < 1e-12,
            "negative direction through planar bounds");
    require(b.intersects({{1,1,0},{-0.0,1,0}},0,10,entry),"parallel at boundary");
    require(!b.intersects({{2,0,2},{-0.0,0,-1}},0,10,entry),"parallel outside");
    require(!b.intersects({{0,0,2},{0,0,-1}},0,1,entry),"interval short");
    b.include(Vec3{1,1,1});
    require(b.intersects({{0,0,0.5},{1,0,0}},0,10,entry) && entry == 0,"ray inside");
    require(!Aabb{}.intersects({{0,0,0},{0,0,1}},0,3,entry),"empty box");
}
void scales() {
    for (double s : {1e-7, 1.0, 1e7}) {
        const Vec3 center{31*s, -12*s, 0};
        const auto sphere = Primitive::sphere(center,s,0);
        const auto plane = [&](double d) {
            return Primitive::triangle(center+Vec3{-s,-s,d},center+Vec3{s,-s,d},
                                       center+Vec3{0,s,d},0);
        };
        const Ray down{center+Vec3{0,0,2*s},{0,0,-1}};
        Hit h, other;
        require(intersectPrimitive(sphere,0,down,0,4*s,h),"sphere scale");
        const Ray grazing = spawnRay(h,normalized(Vec3{1,0,1e-9}));
        require(!intersectPrimitive(sphere,0,grazing,0,s,other),"grazing sphere self hit");
        const auto surface = plane(s);
        require(intersectPrimitive(surface,0,down,0,4*s,h),"triangle scale");
        require(!intersectPrimitive(surface,0,spawnRay(h,normalized(Vec3{1,0,1e-9})),
                                    0,s,other),"grazing plane self hit");
        const Ray up = spawnRay(h,{0,0,1});
        require(intersectPrimitive(plane(s*(1+1e-10)),1,up,0,s,other),"nearby surface skipped");
        Ray shadow;
        double end{};
        require(shadowSegment(h,center+Vec3{0,0,2*s},{0,0,-1},shadow,end),"shadow segment");
        TraceStats stats;
        std::vector<Primitive> clear{surface,plane(2*s),plane(2.1*s)};
        std::vector<Primitive> blocked{surface,plane(2*s),plane(1.9*s)};
        for (Accel mode : {Accel::Brute,Accel::Equal,Accel::Sah}) {
            require(!Intersector(clear,mode).any(shadow,0,end,stats),"sampled light or object behind light blocked it");
            require(Intersector(blocked,mode).any(shadow,0,end,stats),"occluder before light missed");
        }
    }
}
void pathological() {
    TraceStats stats;
    Hit h;
    const Ray ray{{0,0,3},{0,0,-1}};
    const auto sphere = Primitive::sphere({0,0,0},1,0);
    const auto degenerate = Primitive::triangle({-1,0,0},{0,0,0},{1,0,0},0);
    const std::vector<Primitive> empty, single{sphere}, line{degenerate}, repeated(25,sphere);
    for (Accel mode : {Accel::Brute,Accel::Equal,Accel::Sah}) {
        require(!Intersector(empty,mode).closest(ray,0,10,h,stats),"empty BVH");
        require(Intersector(single,mode).closest(ray,0,10,h,stats) && h.t == 2,"singleton BVH");
        require(!Intersector(line,mode).closest(ray,0,10,h,stats),"degenerate triangle");
        require(Intersector(repeated,mode).closest(ray,0,10,h,stats) && h.primitive == 0,
                "same-centroid equal-t tie");
    }
}
void rays() {
    std::mt19937 rng(73401);
    auto random = [&] { return double(rng()) / 4294967296.0; };
    auto coordinate = [&] { return Vec3{random()*8-4,random()*8-4,random()*8-4}; };
    std::vector<Primitive> scene;
    for (int i = 0; i < 200; ++i) {
        const Vec3 p = coordinate();
        if (i%2 == 0) scene.push_back(Primitive::sphere(p,0.2+random()*0.5,i%4));
        else scene.push_back(Primitive::triangle(p,p+coordinate()*0.2,p+coordinate()*0.2,i%4));
    }
    const Intersector brute(scene,Accel::Brute), equal(scene,Accel::Equal), sah(scene,Accel::Sah);
    TraceStats refStats, equalStats, sahStats;
    int hits = 0;
    for (int i = 0; i < 6000; ++i) {
        const Ray ray{coordinate(),normalized(coordinate())};
        const double end = 0.25 + 9*random();
        Hit ref;
        const bool found = brute.closest(ray,0,end,ref,refStats);
        hits += found;
        auto compare = [&](const Intersector& index, TraceStats& stats) {
            Hit h;
            require(index.closest(ray,0,end,h,stats) == found,"BVH hit/miss");
            require(index.any(ray,0,end,stats) == found,"BVH bounded any-hit");
            if (found) {
                require(ref.primitive == h.primitive && ref.material == h.material,"BVH identifier");
                require(std::abs(h.t-ref.t) < 1e-12,"BVH closest t");
                require(length(ref.position-h.position) < 1e-12 && length(ref.normal-h.normal) < 1e-12
                        && ref.frontFace == h.frontFace,"BVH geometry");
            }
        };
        require(brute.any(ray,0,end,refStats) == found,"brute bounded any-hit");
        compare(equal,equalStats);
        compare(sah,sahStats);
    }
    require(hits > 100 && hits < 5900,"mixed reference hit/miss coverage");
    std::cout << "6000 rays, hits=" << hits << ". Closest + any primitive tests brute/equal/SAH "
              << refStats.primitives << "/" << equalStats.primitives << "/" << sahStats.primitives
              << ", BVH box tests " << equalStats.nodes << "/" << sahStats.nodes
              << ", bytes " << equal.memoryBytes() << "/" << sah.memoryBytes()
              << ", build ms " << equal.buildMilliseconds() << "/" << sah.buildMilliseconds() << "\n";
}
}
int main() {
    slabs();
    scales();
    pathological();
    rays();
}
