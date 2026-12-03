#include "pt/geometry.hpp"

#include <cmath>
#include <iostream>
#include <stdexcept>

using namespace pt;
namespace {
void require(bool value, const char* name) {
    if (!value) throw std::runtime_error(name);
}
void near(double value, double expected, const char* label) {
    require(std::abs(value - expected) < 1e-12, label);
}

void tangentIntervals() {
    // At z=0 this ray is exactly one radius from the center, at t=1 for every scale.
    for (double radius : {0x1p-10, 1.0, 0x1p10}) {
        std::vector<Primitive> scene{Primitive::sphere({}, radius, 0)};
        for (Accel mode : {Accel::Brute, Accel::Equal, Accel::Sah}) {
            Intersector index(scene, mode);
            auto check = [&](double x, double lo, double hi, bool expected, double t) {
                Ray ray{{x * radius, 0, radius}, {0, 0, -radius}};
                TraceStats stats;
                Hit hit;
                require(index.closest(ray, lo, hi, hit, stats) == expected, "tangent closest interval");
                require(index.any(ray, lo, hi, stats) == expected, "tangent any interval");
                if (expected) near(hit.t, t, "independent sphere chord distance");
            };
            check(1, 0, 2, true, 1);
            check(1, 1, 2, false, 0);
            check(1, 0, 1, false, 0);
            check(1, 2, 3, false, 0);
            check(1, 0, 0.5, false, 0);
            constexpr double x = 1 - 0x1p-10;
            const double halfChord = std::sqrt((1-x)*(1+x));
            check(x, 0, 1, true, 1 - halfChord);
            check(x, 1, 2, true, 1 + halfChord);
            check(1 + 0x1p-10, 0, 2, false, 0);
        }
    }
}
}

int main() {
    tangentIntervals();
    Hit h;
    const auto sphere = Primitive::sphere({0,0,0}, 1, 3);
    const auto triangle = Primitive::triangle({-1,-1,0},{1,-1,0},{0,1,0}, 7);
    require(intersectPrimitive(sphere, 4, {{0,0,3},{0,0,-2}}, 0, 2, h), "sphere front");
    near(h.t, 1, "sphere non-unit ray distance");
    require(h.frontFace && h.material == 3 && h.primitive == 4 && h.normal.z == 1,
            "sphere attributes");
    require(intersectPrimitive(sphere, 4, {{0,0,0},{1,0,0}}, 0, 2, h), "inside exit");
    near(h.t, 1, "exit distance");
    require(!h.frontFace && h.normal.x == 1, "outward exit normal");
    require(!intersectPrimitive(sphere, 4, {{0,0,3},{0,1,0}}, 0, 100, h), "sphere miss");
    require(intersectPrimitive(sphere, 4, {{1,0,3},{0,0,-1}}, 0, 10, h), "sphere tangent");
    near(h.t, 3, "sphere tangent t");
    require(intersectPrimitive(triangle, 2, {{0,0,2},{0,0,-1}}, 0, 3, h), "triangle front");
    near(h.t, 2, "triangle t");
    require(h.frontFace && h.normal.z == 1, "triangle winding");
    require(!intersectPrimitive(triangle, 2, {{0,0,2},{0,0,-1}}, 0, 2, h), "open far end");
    require(!intersectPrimitive(triangle, 2, {{0,0,2},{0,0,-1}}, 2, 3, h), "open near end");
    require(intersectPrimitive(triangle, 2, {{0,0,-2},{0,0,1}}, 0, 3, h)
            && !h.frontFace && h.normal.z == 1, "triangle back");
    require(!intersectPrimitive(triangle, 2, {{1,1,2},{0,0,-1}}, 0, 3, h), "triangle miss");
    Camera camera{{0,0,3},{0,0,0},{0,1,0},90};
    const Vec3 center = camera.ray(0.5,0.5,2).direction;
    near(center.x,0,"camera center x"); near(center.y,0,"camera center y");
    near(center.z,-1,"camera center z");
    const Vec3 edge = camera.ray(1,0,2).direction;
    near(edge.x / -edge.z,2,"camera right edge");
    near(edge.y / -edge.z,1,"camera top edge");
    near(length(edge),1,"camera normalized");
    const auto ground = Primitive::triangle({-4,0,-4},{0,0,4},{4,0,-4},0);
    require(intersectPrimitive(ground,0,{{0,1,0},{0,-1,0}},0,3,h),"exact ground plane");
    const Ray reflected = spawnRay(h,normalized(Vec3{0.6,0.61,-0.52}));
    require(!intersectPrimitive(ground,0,reflected,0,3,h),"oblique secondary self intersection");
    TraceStats stats;
    std::vector<Primitive> list{triangle,sphere,sphere};
    require(bruteClosest(list, {{0,0,3},{0,0,-1}}, 0, 10, h, stats)
            && h.primitive == 1 && h.t == 2, "brute nearest and tie");
    require(!bruteAny(list, {{0,0,3},{0,0,-1}}, 0, 1.9, stats), "brute bounded any");
    std::cout << "Analytic hits, strict intervals, orientation, camera rays and ties passed.\n";
}
