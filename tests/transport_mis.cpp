#include "pt/transport.hpp"

#include <cmath>
#include <iostream>
#include <numbers>
#include <stdexcept>

namespace {
using namespace pt;
void require(bool value, const char* text) { if (!value) throw std::runtime_error(text); }

Scene fixture() {
    Scene s;
    s.materials.push_back({{0.65,0.65,0.65},{}});
    s.primitives.push_back(Primitive::triangle({-10,0,-10},{0,0,10},{10,0,-10},0));
    addRectangleLight(s,{-1.2,1.35,-0.9},{1.2,0,0},{0,0,1.8},{6,6,6});
    addRectangleLight(s,{0,1.35,-0.9},{1.2,0,0},{0,0,1.8},{10,10,10});
    return s;
}

// Deterministic midpoint quadrature in emitter-area coordinates. The two facing
// parallel planes contribute h^2/r^4; this calculation calls no rendering/PDF code.
double reference() {
    constexpr int n=384;
    double sum=0;
    for (int ix=0; ix<n; ++ix) for (int iz=0; iz<n; ++iz) {
        const double x=-1.2+2.4*(ix+0.5)/n;
        const double z=-0.9+1.8*(iz+0.5)/n;
        const double d2=x*x+z*z+1.35*1.35;
        sum += (x<0 ? 6 : 10)*1.35*1.35/(d2*d2);
    }
    return 0.65/std::numbers::pi*(2.4*1.8)/(n*n)*sum;
}
}

int main() {
    using namespace pt;
    const auto scene=fixture();
    const Intersector accel(scene.primitives,Accel::Sah);
    const Ray down{{0,0.25,0},{0,-1,0}};
    const double expected=reference();
    for (auto mode : {Integrator::Bsdf,Integrator::Nee,Integrator::Mis}) {
        constexpr int samples=16384;
        constexpr int seeds=4;
        double sum=0,sumSquares=0;
        for (int k=0; k<seeds; ++k) {
            double seedSum=0;
            PathStats counts{};
            for (int i=0; i<samples; ++i) {
                const double y=radiance(scene,&accel,down,3,i,129+17*k,1,mode,counts).x;
                require(std::isfinite(y) && y>=0,"invalid sampled radiance");
                seedSum+=y;
                sumSquares+=y*y;
            }
            sum+=seedSum;
            std::cout<<"mode "<<static_cast<int>(mode)<<" seed "<<129+17*k<<" mean "<<seedSum/samples<<"\n";
        }
        constexpr double n=samples*seeds;
        const double mean=sum/n;
        const double se=std::sqrt((sumSquares/n-mean*mean)/(n-1));
        std::cout<<"reference "<<expected<<" mean "<<mean<<" SE "<<se<<std::endl;
        if (std::abs(mean-expected)>5.5*se + expected*0.001) {
            std::cerr<<"estimator_mean_outside_reference\n";
            return 2;
        }
    }
    for (auto mode : {Integrator::Bsdf,Integrator::Nee,Integrator::Mis}) {
        PathStats counts{};
        auto zero=radiance(scene,&accel,down,0,0,0,0,mode,counts);
        require(zero.x==0 && counts.depthLimits==1,"depth counts scattering events");
        auto front=radiance(scene,&accel,{{0.2,0.25,0},{0,1,0}},0,0,0,0,mode,counts);
        require(front.x==10,"camera emitter weight");
        auto back=radiance(scene,&accel,{{0.2,2,0},{0,-1,0}},0,0,0,0,mode,counts);
        require(back.x==0,"backface emission");
    }
}
