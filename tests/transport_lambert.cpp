#include "pt/transport.hpp"

#include <cmath>
#include <iostream>
#include <limits>
#include <stdexcept>
#include <string>

namespace {
using namespace pt;
void require(bool result, const char* what) { if (!result) throw std::runtime_error(what); }
Vec3 trace(const Scene& s, Ray ray, int index, int depth, Integrator mode = Integrator::Bsdf) {
    PathStats stats{};
    return radiance(s,nullptr,ray,0,index,9,depth,mode,stats);
}
}

int main() {
    using namespace pt;
    Scene test;
    test.environment = {2,3,4};
    test.materials.push_back({{0.2,0.4,0.6},{}});
    test.primitives.push_back(Primitive::triangle({-4,0,-4},{0,0,4},{4,0,-4},0));
    const Ray down{{0,1,0},{0,-1,0}};
    for (int i=0; i<128; ++i)
        require(length(trace(test,down,i,1)-Vec3{0.4,1.2,2.4})<1e-12,"Lambert environment identity");
    addRectangleLight(test, {-1,2,-1}, {2,0,0}, {0,0,2}, {5,7,11});
    require(length(trace(test,{{0,1,0},{0,1,0}},0,0)-Vec3{5,7,11})==0,"front emission");
    require(length(trace(test,{{0,3,0},{0,-1,0}},0,0))==0,"back of one-sided light");
    require(length(trace(test,down,0,1,Integrator::Albedo)-test.materials[0].color)==0,"albedo");
    const auto n=trace(test,down,0,1,Integrator::Normal);
    require(n.y==1 && n.x==0.5 && n.z==0.5,"normal");
    require(trace(test,down,0,1,Integrator::Depth).x==0.5,"depth");
    test.environment.x=std::numeric_limits<double>::quiet_NaN();
    bool detected=false;
    try { trace(test,{{10,20,0},{0,1,0}},17,1); }
    catch (const std::runtime_error& error) { detected=std::string(error.what()).find("sample 17")!=std::string::npos; }
    require(detected,"non-finite path locator");
    const auto cornell=makeScene("cornell");
    for (int side : {-1,1}) {
        const Ray floor{{side*1.06,0.03,0.75},{0,-1,0}};
        Vec3 direct{}, indirect{};
        for (int i=0; i<8192; ++i) {
            auto d=trace(cornell,floor,i,1);
            direct=direct+d;
            indirect=indirect+(trace(cornell,floor,i,5)-d);
        }
        direct=direct/8192;
        indirect=indirect/8192;
        require(direct.x>0 && direct.x==direct.y,"neutral direct illumination");
        require(side<0 ? indirect.x>indirect.y*1.2 : indirect.y>indirect.x*1.2,"colored indirect illumination");
        std::cout<<"side "<<side<<" direct "<<direct.x<<" indirect RGB "<<indirect.x<<" "<<indirect.y<<" "<<indirect.z<<"\n";
    }
}
