#include "transport_checks.hpp"
#include "scene_gpu.hpp"
#include "pt_version.hpp"
#import <Foundation/Foundation.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <numbers>
#include <sstream>
#include <stdexcept>
#include <string>
#include <vector>

namespace {
using namespace pt;
using namespace pt::metal;

struct Assertion : std::runtime_error {
    std::string label;
    Assertion(std::string name, const std::string& details)
        : std::runtime_error(name + ": " + details), label(std::move(name)) {}
};

void require(bool valid,const std::string& label,const std::string& detail) {
    if (!valid) throw Assertion(label,detail);
}
NSString* ns(const std::string& s) { return [NSString stringWithUTF8String:s.c_str()]; }
NSArray* rgb(Vec3 a) { return @[@(a.x),@(a.y),@(a.z)]; }
Vec3 xyz(PtF4 a) { return {a.x,a.y,a.z}; }
PtF4 f4(Vec3 a,float w=0) { return {float(a.x),float(a.y),float(a.z),w}; }

void near(double actual,double expected,double absTol,double relTol,const std::string& name) {
    if (std::isfinite(actual) && std::abs(actual-expected)<=absTol+relTol*std::abs(expected)) return;
    std::ostringstream detail;
    detail.precision(10);
    detail<<"expected "<<expected<<" actual "<<actual<<" absolute tolerance "<<absTol<<" relative tolerance "<<relTol;
    throw Assertion(name,detail.str());
}
void near(Vec3 actual,Vec3 expected,double absTol,double relTol,const std::string& name) {
    for (int c=0;c<3;++c) near(actual[c],expected[c],absTol,relTol,name);
}

id<MTLBuffer> buffer(const Context& ctx,const void* data,size_t bytes) {
    auto result=data ? [ctx.device newBufferWithBytes:data length:bytes options:MTLResourceStorageModeShared]
                     : [ctx.device newBufferWithLength:bytes options:MTLResourceStorageModeShared];
    if (!result) throw std::runtime_error("transport debug buffer allocation failed");
    return result;
}

template<class Encode>
void dispatch(const Context& ctx,id<MTLComputePipelineState> pipeline,unsigned count,Encode bind) {
    auto cb=[ctx.queue commandBuffer];
    auto enc=[cb computeCommandEncoder];
    if (!enc) throw std::runtime_error("transport debug encoder missing");
    [enc setComputePipelineState:pipeline];
    bind(enc);
    const auto group=std::min<NSUInteger>(32,pipeline.maxTotalThreadsPerThreadgroup);
    [enc dispatchThreadgroups:MTLSizeMake((count+group-1)/group,1,1) threadsPerThreadgroup:MTLSizeMake(group,1,1)];
    [enc endEncoding]; [cb commit]; [cb waitUntilCompleted];
    if (cb.status!=MTLCommandBufferStatusCompleted)
        throw std::runtime_error(cb.error.localizedDescription.UTF8String ?: "transport debug command failed");
}

struct BsdfCase {
    const char* name; Material m;
    Vec3 wo,wi;
    bool front=true;
    float u=0.36f,v=0.75f,component=0.8f;
};

NSArray* bsdf_cases(const Context& ctx) {
    const Vec3 n{0,1,0}, oblique{0.6,0.8,0}, tangent=normalized({1,0.03,0});
    const Material lambert{{0.3,0.4,0.6},{}}, glass{{1,1,1},{},MaterialType::Glass,0,1.5};
    const auto metal=[](double r){return Material{{0.83,0.55,0.29},{},MaterialType::Metal,r};};
    const double critical=std::asin(1/1.5);
    auto ang=[](double a){return Vec3{std::sin(a),std::cos(a),0};};
    const std::vector<BsdfCase> cases{
        {"Lambert cosine PDF",lambert,oblique,n},
        {"GGX normal",metal(0.55),n,n},
        {"GGX grazing",metal(0.7),tangent,normalized({-0.8,0.1,0.2})},
        {"GGX below horizon rejected",metal(0.9),n,n,true,0.98f},
        {"GGX minimum continuous lobe",metal(0.02),n,n,true,0,0},
        {"GGX delta below cutoff",metal(std::nextafter(0.02f,0.f)),n,n},
        {"GGX double below cutoff rounds onto float threshold",metal(0.0199999999),n,n},
        {"Glass normal reflection",glass,n,n,true,0,0,0.01f},
        {"Glass normal transmission",glass,n,n,true,0,0,0.5f},
        {"Glass oblique entry",glass,oblique,n,true,0,0,0.99f},
        {"Glass oblique exit",glass,ang(critical-0.03),n,false,0,0,0.999f},
        {"Glass total internal reflection",glass,ang(critical+0.03),n,false,0,0,0.999f},
        {"Glass matched IOR",{{1,1,1},{},MaterialType::Glass,0,1.0},oblique,n,true,0,0,0.5f}};
    Scene source;
    source.camera={{0,0,2},{0,0,0},{0,1,0},45};
    std::vector<PtF4> args;
    for (const auto& c:cases) {
        source.materials.push_back(c.m);
        args.insert(args.end(),{f4(n,c.u),f4(c.wo,c.v),f4(c.wi,c.component),{c.front?1.f:0.f,0,0,0}});
    }
    const uint32_t count=uint32_t(cases.size());
    const auto packed=pack_scene(source);
    auto mats=buffer(ctx,packed.materials.data(),packed.materials.size()*sizeof(PtMaterial));
    auto input=buffer(ctx,args.data(),args.size()*sizeof(PtF4));
    auto output=buffer(ctx,nullptr,args.size()*sizeof(PtF4));
    dispatch(ctx,compute_pipeline(ctx,@"pt_bsdf_query"),count,[&](id<MTLComputeCommandEncoder> enc){
        [enc setBuffer:mats offset:0 atIndex:0]; [enc setBuffer:input offset:0 atIndex:1];
        [enc setBuffer:output offset:0 atIndex:2]; [enc setBytes:&count length:sizeof(count) atIndex:3];
    });
    std::vector<PtF4> out(args.size());
    std::memcpy(out.data(),output.contents,output.length);
    NSMutableArray* records=[NSMutableArray array];
    for (size_t i=0;i<cases.size();++i) {
        const auto& c=cases[i];
        const auto *d=out.data()+4*i;
        auto sample=sampleBsdf(c.m,n,c.front,c.wo,c.u,c.v,c.component);
        const auto f=evaluateBsdf(c.m,n,c.wo,c.wi);
        const double pdf=pdfBsdf(c.m,n,c.wo,c.wi);
        const double fresnel=dielectricFresnel(dot(n,c.wo),c.front?1:c.m.ior,c.front?c.m.ior:1);
        const std::string label=c.name;
        near(xyz(d[0]),f,3e-6,2e-4,label+" eval");
        near(d[0].w,pdf,3e-6,2e-4,label+" solid-angle PDF");
        near(d[3].x,sample.valid?1:0,0,0,label+" valid flag");
        near(d[3].y,sample.delta?1:0,0,0,label+" sample delta flag");
        near(d[3].w,isDelta(c.m)?1:0,0,0,label+" material delta flag");
        near(d[3].z,fresnel,3e-6,6e-5,label+" Fresnel");
        if (sample.valid) {
            near(xyz(d[1]),sample.wi,5e-6,6e-5,label+" sample direction");
            near(d[1].w,sample.pdf,3e-6,3e-4,label+" sample PDF");
            near(xyz(d[2]),sample.weight,8e-6,3e-4,label+" sample weight");
            near(d[2].w,sample.etaScale,3e-6,6e-5,label+" etaScale");
        }
        [records addObject:@{@"case":ns(label),@"source_roughness":@(c.m.roughness),
             @"packed_roughness":@(packed.materials[i].color.w),@"cpu_f":rgb(f),@"gpu_f":rgb(xyz(d[0])),
             @"cpu_pdf":@(pdf),@"gpu_pdf":@(d[0].w),@"cpu_fresnel":@(fresnel),@"gpu_fresnel":@(d[3].z),
             @"valid":@(d[3].x),@"delta":@(d[3].y),@"cpu_wi":rgb(sample.wi),@"gpu_wi":rgb(xyz(d[1])),
             @"cpu_sample_pdf":@(sample.pdf),@"gpu_sample_pdf":@(d[1].w),@"cpu_weight":rgb(sample.weight),
             @"gpu_weight":rgb(xyz(d[2])),@"cpu_eta_scale":@(sample.etaScale),@"gpu_eta_scale":@(d[2].w)}];
    }
    return records;
}

struct FixedScene {
    const Context& ctx;
    GpuScene scene;
    id<MTLComputePipelineState> pipeline;
    FixedScene(const Context& ctx,const Scene& s) :
        ctx(ctx),scene(upload_scene(ctx,pack_scene(s))),pipeline(compute_pipeline(ctx,@"pt_fixed_paths")) {}
    std::vector<Vec3> trace(Ray ray,uint32_t count,uint32_t pixel,uint32_t first,uint64_t seed,
                            uint32_t depth,Integrator mode) {
        std::vector<PtRay> rays(count,{f4(ray.origin,0),f4(ray.direction,std::numeric_limits<float>::infinity())});
        auto input=buffer(ctx,rays.data(),rays.size()*sizeof(PtRay));
        auto output=buffer(ctx,nullptr,count*sizeof(PtF4));
        std::array<uint32_t,4> flags{};
        auto errors=buffer(ctx,flags.data(),sizeof(flags));
        const PtU4 params[]={{count,pixel,first,depth},{uint32_t(seed),uint32_t(seed>>32),uint32_t(mode),1}};
        dispatch(ctx,pipeline,count,[&](id<MTLComputeCommandEncoder> enc) {
            bind_scene(enc,scene);
            [enc setBuffer:input offset:0 atIndex:6]; [enc setBytes:params length:sizeof(params) atIndex:7];
            [enc setBuffer:output offset:0 atIndex:8]; [enc setBuffer:errors offset:0 atIndex:9];
        });
        std::memcpy(flags.data(),errors.contents,sizeof(flags));
        require(flags==std::array<uint32_t,4>{},"fixed path diagnostics","GPU error counters nonzero");
        std::vector<PtF4> returned(count);
        std::memcpy(returned.data(),output.contents,output.length);
        std::vector<Vec3> result;
        result.reserve(count);
        for (const auto& p:returned) {
            require(p.w==1 && finite(xyz(p)),"fixed path diagnostics","failed or nonfinite output");
            result.push_back(xyz(p));
        }
        return result;
    }
};

Scene base_scene() {
    Scene s; s.camera={{0,2,3},{0,0,0},{0,1,0},40}; return s;
}

Scene two_lights() {
    auto s=base_scene();
    s.materials.push_back({{0.65,0.65,0.65},{}});
    s.primitives.push_back(Primitive::triangle({-10,0,-10},{0,0,10},{10,0,-10},0));
    addRectangleLight(s,{-1.2,1.35,-0.9},{1.2,0,0},{0,0,1.8},{6,6,6});
    addRectangleLight(s,{0,1.35,-0.9},{1.2,0,0},{0,0,1.8},{10,10,10});
    return s;
}

NSArray* directed(const Context& ctx) {
    NSMutableArray* records=[NSMutableArray array];
    auto test=[&](const char* name,const Scene& scene,Ray primary,uint32_t pixel,uint32_t sample,
                  uint64_t seed,uint32_t depth,Integrator mode,Vec3 expected){
        FixedScene gpu(ctx,scene);
        auto value=gpu.trace(primary,1,pixel,sample,seed,depth,mode).front();
        PathStats stats{};
        auto cpu=radiance(scene,nullptr,primary,pixel,sample,seed,depth,mode,stats);
        near(cpu,expected,1e-8,1e-7,std::string(name)+" CPU analytic reference");
        near(value,expected,1e-5,4e-5,name);
        [records addObject:@{@"assertion":ns(name),@"pixel":@(pixel),@"sample":@(sample),
            @"seed":@(seed),@"depth":@(depth),@"expected":rgb(expected),@"cpu":rgb(cpu),@"gpu":rgb(value)}];
    };
    auto s=two_lights();
    const Ray down{{0,0.25,0},{0,-1,0}};
    constexpr unsigned pixel=3, sample=0, seed=129;
    // Independent sampled-area geometry on two facing horizontal planes.
    const auto rnd=[](unsigned d){return sample1D(pixel,sample,d,seed);};
    const int light=rnd(2)<0.5 ? 0 : 1;
    const double x=(light?0:-1.2)+1.2*rnd(3), z=-0.9+1.8*rnd(4), h=1.35;
    const double r2=x*x+z*z+h*h;
    const double direct=(light?10:6)*0.65/std::numbers::pi*(1.2*1.8)*2*h*h/(r2*r2);
    test("rectangle PMF direct radiance",s,down,pixel,sample,seed,1,Integrator::Nee,{direct,direct,direct});

    auto mirror=base_scene();
    mirror.materials.push_back({{1,1,1},{},MaterialType::Metal,0});
    mirror.primitives.push_back(Primitive::triangle({-4,-3,0},{4,-3,0},{0,5,0},0));
    addRectangleLight(mirror,{-2,-2,6},{0,4,0},{4,0,0},{2,4,6});
    const Ray toMirror{{0,0,0.25},{0,0,-1}};
    test("delta emission after mirror",mirror,toMirror,1,0,73,1,Integrator::Mis,{2,4,6});

    const int mat=int(mirror.materials.size());
    mirror.materials.push_back({{1,1,1},{},MaterialType::Glass,0,1.5});
    mirror.primitives.push_back(Primitive::sphere({0,0,2},0.375,mat));
    mirror.primitives.push_back(Primitive::sphere({0,0,4},0.375,mat));
    // Scatter 0 at the mirror, 1/2 at the first sphere, and 3/4 at the second.
    // At 3, beta=4/9 and etaScale=9/4. uRR=0.767676 lies between 4/9 and 0.95.
    // Both correct roulette decisions survive and divide beta by 0.95.
    const Vec3 expected=Vec3{2,4,6}/(0.95*0.95);
    test("glass RR eta compensation",mirror,toMirror,1,10,73,5,Integrator::Mis,expected);

    // Both planes and the primary origin are exact binary32 values. Their
    // eight-ULP separation tests the secondary origin and the finite light endpoint.
    constexpr double gap=8.0*0x1p-23;
    auto thin=base_scene();
    thin.materials.push_back({{1,1,1},{},MaterialType::Metal,0});
    thin.primitives.push_back(Primitive::triangle({-1,-1,1},{1,-1,1},{0,1,1},0));
    addRectangleLight(thin,{-gap/2,-gap/2,1+gap},{0,gap,0},{gap,0,0},{2,4,6});
    const Ray inGap{{0,0,1+gap/2},{0,0,-1}};
    test("mirror sees emitter eight float ULPs away",thin,inGap,pixel,sample,seed,1,Integrator::Mis,{2,4,6});
    thin.materials[0]={{0.75,0.75,0.75},{},MaterialType::Lambert};
    const double u=rnd(3)-0.5,v=rnd(4)-0.5;
    const double relativeR2=1+u*u+v*v; // normalized by squared gap; rectangle area = gap²
    const double factor=0.75/(std::numbers::pi*relativeR2*relativeR2);
    test("finite NEE shadow segment in eight-ULP gap",thin,inGap,pixel,sample,seed,1,Integrator::Nee,
         Vec3{2,4,6}*factor);
    return records;
}

NSArray* quadrature(const Context& ctx) {
    const auto scene=two_lights();
    FixedScene gpu(ctx,scene);
    constexpr unsigned grid=192,count=4096;
    double integral=0;
    for (unsigned x=0;x<grid;++x) for (unsigned z=0;z<grid;++z) {
        const double px=-1.2+2.4*(x+0.5)/grid,pz=-0.9+1.8*(z+0.5)/grid;
        const double h2=1.35*1.35,r2=px*px+pz*pz+h2;
        integral+=(px<0?6:10)*h2/(r2*r2);
    }
    integral*=0.65/std::numbers::pi*(2.4*1.8)/(grid*grid);
    NSMutableArray* modes=[NSMutableArray array];
    for (Integrator mode:{Integrator::Bsdf,Integrator::Nee,Integrator::Mis}) {
        NSMutableArray* seeds=[NSMutableArray array];
        double total=0,square=0;
        for (unsigned seed:{129,146,163,180}) {
            const auto samples=gpu.trace({{0,0.25,0},{0,-1,0}},count,3,0,seed,1,mode);
            double sum=0;
            for (const auto y:samples) {
                require(y.x>=0 && y.x==y.y && y.x==y.z,"facing planes neutral radiance","invalid spectral or negative sample");
                sum+=y.x;square+=y.x*y.x;
            }
            [seeds addObject:@{@"seed":@(seed),@"n":@(count),@"mean":@(sum/count)}];
            total+=sum;
        }
        const double n=count*4,mean=total/n,se=std::sqrt(std::max(0.,square/n-mean*mean)/(n-1));
        const double tol=5.5*se+integral*0.001; // historical CPU threshold includes grid error
        near(mean,integral,tol,0,"two-light quadrature estimator mean");
        [modes addObject:@{@"integrator":@(uint32_t(mode)),@"independent_seeds":seeds,@"quadrature":@(integral),
            @"quadrature_grid":@(grid),@"mean":@(mean),@"standard_error":@(se),@"samples":@(uint32_t(n)),
            @"approx_mean_ci95":@[@(mean-1.96*se),@(mean+1.96*se)],@"acceptance_half_width":@(tol)}];
    }
    return modes;
}
} // namespace

int transport_checks(const pt::metal::Context& ctx) {
    auto report=[@{@"source_sha":@PT_SHA,@"configuration":@PT_CONFIG,@"backend":@"metal",
        @"operation":@"transport_checks",@"device":ctx.device.name,@"registry_id":@(ctx.device.registryID),
        @"library":ns(ctx.library_path),@"os":NSProcessInfo.processInfo.operatingSystemVersionString} mutableCopy];
    int result=0;
    try {
        report[@"directed"]=directed(ctx);
        report[@"bsdf"]=bsdf_cases(ctx);
        report[@"quadrature"]=quadrature(ctx);
        report[@"ok"]=@YES;
    } catch (const Assertion& failure) {
        report[@"assertion"]=ns(failure.label); report[@"error"]=ns(failure.what()); result=1;
    } catch (const std::exception& e) {
        report[@"error"]=ns(e.what()); result=1;
    }
    if (result) report[@"ok"]=@NO;
    NSError* err=nil;
    NSData* data=[NSJSONSerialization dataWithJSONObject:report options:NSJSONWritingSortedKeys error:&err];
    if (!data) throw std::runtime_error(err.localizedDescription.UTF8String ?: "invalid transport check JSON");
    std::fwrite(data.bytes,1,data.length,stdout); std::putchar('\n');
    return result;
}
