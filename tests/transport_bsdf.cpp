#include "pt/transport.hpp"

#include <algorithm>
#include <cmath>
#include <iostream>
#include <numbers>
#include <limits>
#include <string>
#include <stdexcept>

namespace {
using namespace pt;
void require(bool ok, const char* message) { if (!ok) throw std::runtime_error(message); }
bool close(double a,double b,double tolerance=1e-11) { return std::abs(a-b)<tolerance; }

void testGlass() {
    const Material glass{{1,1,1},{},MaterialType::Glass,0,1.5};
    const Vec3 n{0,1,0};
    require(close(dielectricFresnel(1,1,1.5),0.04),"fresnel normal entry");
    require(close(dielectricFresnel(1,1.5,1),0.04),"fresnel normal exit");
    const auto a=sampleBsdf(glass,n,true,n,0,0,0.9);
    const auto b=sampleBsdf(glass,-n,false,-n,0,0,0.9);
    require(a.valid && b.valid && a.delta && b.delta && a.pdf==0 && b.pdf==0,"delta transmission");
    require(close(a.weight.x,4./9.) && close(b.weight.x,2.25) && close(a.weight.x*b.weight.x,1),"radiance eta");
    require(close(a.weight.x*a.etaScale,1) && close(b.weight.x*b.etaScale,1),"RR eta scale");
    const double critical=std::asin(1./1.5);
    for (const double angle : {critical-0.01,critical+0.01}) {
        const Vec3 wo{std::sin(angle),std::cos(angle),0};
        const auto scattered=sampleBsdf(glass,n,false,wo,0,0,0.9999999);
        if (angle>critical) {
            require(dielectricFresnel(wo.y,1.5,1)==1 && scattered.wi.y>0 && close(scattered.weight.x,1),"TIR");
        } else {
            require(scattered.wi.y<0 && close(scattered.wi.x,-wo.x*1.5),"Snell exit");
        }
    }
    const Vec3 oblique{0.5,std::sqrt(0.75),0};
    const auto trans=sampleBsdf(glass,n,true,oblique,0,0,0.99);
    require(close(trans.wi.x,-1./3.) && trans.wi.y<0 && close(length(trans.wi),1),"Snell entry");
    require(pdfBsdf(glass,n,oblique,n)==0 && length(evaluateBsdf(glass,n,oblique,n))==0,"delta continuous pdf");
}

void testClosedGlassSphere() {
    Scene s;
    s.materials.push_back({{1,1,1},{},MaterialType::Glass,0,1.5});
    s.primitives.push_back(Primitive::sphere({0,0,0},1,0));
    addRectangleLight(s,{-1,-2,-1},{0,0,2},{2,0,0},{2,4,6});
    const Ray ray{{0,2,0},{0,-1,0}};
    for (auto mode : {Integrator::Bsdf,Integrator::Nee,Integrator::Mis}) {
        int transmitted=0;
        for (int i=0; i<4096; ++i) {
            PathStats stats{};
            const auto value=radiance(s,nullptr,ray,9,i,123,2,mode,stats);
            if (value.x==0) continue;
            require(length(value-Vec3{2,4,6})<1e-10,"glass sphere eta cancellation");
            ++transmitted;
        }
        // At normal incidence each of two independent surfaces transmits with p=0.96.
        require(std::abs(transmitted/4096.0-0.96*0.96)<0.021,"two-interface Fresnel transmission");
    }
}

void testInvalidInputs() {
    Scene s;
    s.materials.push_back({{1,1,1},{},MaterialType::Metal,0.5});
    s.primitives.push_back(Primitive::sphere({0,0,0},1,0));
    const double nan=std::numeric_limits<double>::quiet_NaN();
    const auto rejected=[&](Ray ray) {
        PathStats stats{};
        try { radiance(s,nullptr,ray,8,19,3,2,Integrator::Mis,stats); }
        catch (const std::runtime_error& e) {
            return std::string(e.what()).find("pixel 8, sample 19, bounce 0")!=std::string::npos;
        }
        return false;
    };
    require(rejected({{0,2,0},{0,nan,0}}),"non-finite ray location");
    s.materials[0].roughness=nan;
    require(rejected({{0,2,0},{0,-1,0}}),"non-finite roughness location");
    s.materials[0].type=MaterialType::Glass;
    s.materials[0].ior=nan;
    require(rejected({{0,2,0},{0,-1,0}}),"non-finite IOR location");
}

void testMetal(double roughness, double cosine) {
    const Material m{{0.83,0.55,0.29},{},MaterialType::Metal,roughness};
    const Vec3 n{0,1,0};
    const Vec3 wo{std::sqrt(1-cosine*cosine),cosine,0};
    constexpr int samples=60000;
    Vec3 sampled{}, integral{};
    double valid=0, pdfIntegral=0;
    for (int i=0; i<samples; ++i) {
        const double u=sample1D(98,i,0,32), v=sample1D(98,i,1,32);
        const auto s=sampleBsdf(m,n,true,wo,u,v,0);
        if (s.valid) {
            require(!s.delta && finite(s.weight) && close(length(s.wi),1),"finite rough-metal sample");
            const double pdf=pdfBsdf(m,n,wo,s.wi);
            require(pdf>0 && close(s.pdf,pdf) && length(s.weight-evaluateBsdf(m,n,wo,s.wi)*(s.wi.y/pdf))<1e-11,"sample eval PDF consistency");
            valid+=1;
            sampled=sampled+s.weight;
        }
        // Independent quadrature in uniformly distributed solid angle.
        const double y=(i+0.5)/samples;
        const double phi=2*std::numbers::pi*std::fmod(i*0.61803398874989485,1.);
        const Vec3 wi{std::sqrt(1-y*y)*std::cos(phi),y,std::sqrt(1-y*y)*std::sin(phi)};
        integral=integral+evaluateBsdf(m,n,wo,wi)*(2*std::numbers::pi*y/samples);
        pdfIntegral+=pdfBsdf(m,n,wo,wi)*2*std::numbers::pi/samples;
    }
    sampled=sampled/samples;
    require(std::abs(valid/samples-pdfIntegral)<0.013,"directional PDF mass");
    require(length(integral-sampled)<0.019,"furnace sampling versus hemisphere integral");
    require(sampled.x<=1.01 && sampled.z>=0 && sampled.x>sampled.z,"rough metal energy");
    std::cout<<"roughness "<<roughness<<" cosO "<<cosine<<" sampled "<<sampled.x<<" integral "<<integral.x<<" accepted "<<valid/samples<<" PDF mass "<<pdfIntegral<<"\n";
}

void testRoughnessBoundary() {
    Material m{{0.8,0.6,0.2},{},MaterialType::Metal,0.02};
    const Vec3 n{0,1,0};
    const double alpha=m.roughness*m.roughness;
    const double expected=1/(4*std::numbers::pi*alpha*alpha);
    require(close(pdfBsdf(m,n,n,n)/expected,1),"minimum continuous roughness PDF");
    require(close(evaluateBsdf(m,n,n,n).x/(0.8*expected),1),"minimum continuous roughness Eval");
    const Vec3 grazing{1,1e-190,0};
    const Vec3 mirror{-1,1e-190,0};
    require(close(pdfBsdf(m,n,grazing,mirror)*grazing.y/expected,1),"grazing half-vector length");
    require(finite(evaluateBsdf(m,n,grazing,mirror)),"grazing Smith factors");
    m.roughness=std::nextafter(0.02,0.);
    require(isDelta(m) && pdfBsdf(m,n,n,n)==0,"explicit roughness boundary");
}

void testDeltaEmitter() {
    Scene s;
    s.materials.push_back({{0.9,0.8,0.7},{},MaterialType::Metal,0.01});
    s.primitives.push_back(Primitive::triangle({-5,0,-5},{0,0,5},{5,0,-5},0));
    addRectangleLight(s,{-1,2,-1},{2,0,0},{0,0,2},{4,5,6});
    const Ray down{{0,1,0},{0,-1,0}};
    for (auto mode : {Integrator::Bsdf,Integrator::Nee,Integrator::Mis}) {
        PathStats stats;
        const auto value=radiance(s,nullptr,down,1,0,3,1,mode,stats);
        require(length(value-Vec3{3.6,4,4.2})<1e-11,"delta emitter receives unit MIS weight");
    }
}
}

int main() {
    testGlass();
    testInvalidInputs();
    testClosedGlassSphere();
    testMetal(0.3,0.7);
    testMetal(0.55,1);
    testMetal(0.85,0.24);
    testRoughnessBoundary();
    testDeltaEmitter();
}
