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
int metal(Scene& s, Vec3 f0, double roughness) {
    s.materials.push_back({f0,{},MaterialType::Metal,roughness});
    return static_cast<int>(s.materials.size())-1;
}

Scene gallery(double roughness) {
    Scene s;
    s.camera={{0.32,1.48,4.95},{0,0.81,-0.15},{0,1,0},37};
    const int graphite=matte(s,{0.095,0.125,0.15});
    const int slate=matte(s,{0.21,0.26,0.29});
    const int ivory=matte(s,{0.65,0.63,0.56});
    const int teal=matte(s,{0.055,0.32,0.32});
    const int ochre=matte(s,{0.62,0.31,0.11});
    // Two-tone floor and narrow colored strips appear distorted through the glass.
    for (int x=-5; x<5; ++x) for (int z=-4; z<6; ++z)
        panel(s,{0.7*x,0,0.7*z},{0,0,0.7},{0.7,0,0},(x+z)%2==0 ? slate : graphite);
    panel(s,{-4,0,-2.25},{8,0,0},{0,4.5,0},graphite);
    for (int i=0; i<19; ++i) {
        const double x=-3.5+i*0.38;
        block(s,{x,0,-2.18},0.075,3.9,0.065,0,i%4==0 ? ochre : teal);
    }
    block(s,{-1.02,0,-0.1},1.20,0.13,1.15,0.05,ivory);
    block(s,{0.08,0,-0.48},1.10,0.36,1.1,-0.08,graphite);
    block(s,{1.08,0,0.04},1.05,0.10,1.0,-0.08,ivory);
    const int copper=metal(s,{0.95,0.60,0.37},roughness);
    const int brushed=metal(s,{0.8,0.83,0.88},0.49);
    s.materials.push_back({{1,1,1},{},MaterialType::Glass,0,1.5});
    const int glass=static_cast<int>(s.materials.size())-1;
    s.primitives.push_back(Primitive::sphere({-1.02,0.68,-0.10},0.55,copper));
    s.primitives.push_back(Primitive::sphere({0.08,0.90,-0.48},0.54,glass));
    s.primitives.push_back(Primitive::sphere({1.08,0.59,0.04},0.49,brushed));
    addRectangleLight(s,{-2.35,3.6,-0.2},{2.6,0,0},{0,0,1.75},{13,11.9,10.9});
    addRectangleLight(s,{2.8,0.5,-0.9},{0,0,1.5},{0,2.2,0},{5.9,7.5,9});
    return s;
}

Scene lab() {
    Scene s;
    s.camera={{4.4,4.5,5.5},{0,0.34,0},{0,1,0},38};
    const int base=matte(s,{0.22,0.26,0.29});
    const int side=matte(s,{0.12,0.17,0.23});
    const int palette[]={matte(s,{0.12,0.42,0.50}),matte(s,{0.09,0.26,0.39}),
        matte(s,{0.77,0.50,0.21}),matte(s,{0.66,0.25,0.14}),matte(s,{0.67,0.66,0.55})};
    panel(s,{-20,-0.18,-20},{0,0,40},{40,0,0},side);
    block(s,{0,-0.18,0},5.45,0.18,5.45,0,base);
    // A reproducible ridged array offers many closely spaced visibility tests.
    for (int x=-5; x<=5; ++x) for (int z=-5; z<=5; ++z) {
        const double wave=0.5+0.5*std::cos(0.66*x+0.46*z);
        const double r=0.11+0.12*wave;
        const int band=(x+z+12)/3%5;
        s.primitives.push_back(Primitive::sphere({0.47*x,r,0.47*z},r,palette[band]));
    }
    addRectangleLight(s,{-1.7,3.2,0.6},{1.05,0,0},{0,0,1.1},{35,30,24});
    addRectangleLight(s,{1.6,3.65,-2.5},{1.4,0,0},{0,0,0.8},{13,17,22});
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

Scene makeScene(std::string_view name, double galleryRoughness) {
    if (name == "cornell") return cornell();
    if (name == "gallery") return gallery(galleryRoughness);
    if (name == "lab") return lab();
    throw std::invalid_argument("unknown scene: " + std::string(name));
}
}
