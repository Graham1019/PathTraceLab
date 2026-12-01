#include "pt/transport.hpp"

#include <cmath>
#include <stdexcept>
#include <string>

namespace pt {
namespace {

int matte(Scene& scene, Vec3 color) {
    scene.materials.push_back({color,{}});
    return static_cast<int>(scene.materials.size()) - 1;
}

void panel(Scene& s, Vec3 p, Vec3 u, Vec3 v, int material) {
    s.primitives.push_back(Primitive::triangle(p, p+u, p+u+v, material));
    s.primitives.push_back(Primitive::triangle(p, p+u+v, p+v, material));
}

void block(Scene& s, Vec3 center, double width, double height, double depth, double yaw, int material) {
    const Vec3 x = Vec3{std::cos(yaw),0,-std::sin(yaw)} * width;
    const Vec3 z = Vec3{std::sin(yaw),0,std::cos(yaw)} * depth;
    const Vec3 y{0,height,0};
    const Vec3 p = center - (x+z)*0.5;
    // The bottom is flush with the floor; the five exposed faces are sufficient.
    panel(s,p+y,z,x,material);
    panel(s,p+z,x,y,material);
    panel(s,p,y,x,material);
    panel(s,p,z,y,material);
    panel(s,p+x,y,z,material);
}

Scene cornell() {
    Scene s;
    s.camera = {{0,1.19,4.55},{0,1.14,0},{0,1,0},38.5};
    const int white = matte(s,{0.74,0.74,0.74});
    const int red = matte(s,{0.68,0.065,0.04});
    const int green = matte(s,{0.085,0.53,0.13});
    panel(s,{-1.2,0,-1.2},{0,0,2.4},{2.4,0,0},white);
    panel(s,{-1.2,2.4,-1.2},{2.4,0,0},{0,0,2.4},white);
    panel(s,{-1.2,0,-1.2},{2.4,0,0},{0,2.4,0},white);
    panel(s,{-1.2,0,-1.2},{0,2.4,0},{0,0,2.4},red);
    panel(s,{1.2,0,-1.2},{0,0,2.4},{0,2.4,0},green);
    block(s,{-0.48,0,-0.43},0.62,1.32,0.65,-0.30,white);
    block(s,{0.46,0,0.24},0.65,0.64,0.68,0.31,white);
    addRectangleLight(s,{-0.35,2.395,-0.42},{0.70,0,0},{0,0,0.70},{17,17,17});
    return s;
}
}

void addRectangleLight(Scene& s, Vec3 p, Vec3 u, Vec3 v, Vec3 emission) {
    const auto c = cross(u,v);
    const double area = length(c);
    if (!(area > 0) || !std::isfinite(area) || !finite(emission)) throw std::invalid_argument("invalid rectangle light");
    const int mat = static_cast<int>(s.materials.size());
    s.materials.push_back({{},emission});
    s.lights.push_back({p,u,v,c/area,area,static_cast<int>(s.primitives.size()),mat});
    panel(s,p,u,v,mat);
}

Scene makeScene(std::string_view name) {
    if (name == "cornell") return cornell();
    throw std::invalid_argument("unknown scene: " + std::string(name));
}
}
