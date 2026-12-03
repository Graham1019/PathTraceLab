#include "film_checks.hpp"
#include "path_film.hpp"
#include "pt_version.hpp"

#import <Foundation/Foundation.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <sstream>
#include <stdexcept>
#include <string>

namespace {
using namespace pt;
using namespace pt::metal;

void check(bool ok, const std::string& message) {
    if (!ok) throw std::runtime_error(message);
}
NSString* ns(const std::string& value) { return [NSString stringWithUTF8String:value.c_str()]; }
NSString* hex64(uint64_t value) {
    return [NSString stringWithFormat:@"0x%016llx", static_cast<unsigned long long>(value)];
}
NSArray* rgb(Vec3 v) { return @[@(v.x), @(v.y), @(v.z)]; }

NSArray* rng_check(const Context& ctx) {
    struct alignas(32) Key { uint64_t pixel, sample, dimension, seed; };
    static_assert(sizeof(Key)==32);
    constexpr std::array<Key,7> keys{{
        {0,0,0,0}, {0,0,1,0}, {17,3,5,11}, {1ULL<<32,7,2,5},
        {3,1ULL<<32,6,2}, {2,3,19,1ULL<<32}, {UINT64_MAX,UINT64_MAX,UINT32_MAX,UINT64_MAX}}};
    // Frozen SplitMix64 vectors, in addition to the independent CPU sample1D check below.
    constexpr std::array<uint64_t,7> golden{0x30891d2338f0e888ULL,0xac47a045eceead64ULL,
        0xda584bc49483ce21ULL,0x058324eceb735536ULL,0x2b3b3847671ad6e1ULL,
        0xd6f29d0d9d96d6cdULL,0xdcd2b4f7d48f72f2ULL};
    const uint32_t count=keys.size();
    auto input=[ctx.device newBufferWithBytes:keys.data() length:sizeof(keys) options:MTLResourceStorageModeShared];
    auto output=[ctx.device newBufferWithLength:(count+1)*sizeof(PtU4) options:MTLResourceStorageModeShared];
    auto fn=[ctx.library newFunctionWithName:@"pt_rng_probe"];
    check(input && output && fn,"RNG resources or kernel missing");
    std::memset(output.contents,0x6d,output.length);
    NSError* error=nil;
    auto pipe=[ctx.device newComputePipelineStateWithFunction:fn error:&error];
    check(pipe != nil,error.localizedDescription.UTF8String ?: "RNG pipeline unavailable");
    auto cb=[ctx.queue commandBuffer];
    auto enc=[cb computeCommandEncoder];
    check(enc != nil,"RNG command encoder unavailable");
    [enc setComputePipelineState:pipe];
    [enc setBuffer:input offset:0 atIndex:0];
    [enc setBuffer:output offset:0 atIndex:1];
    [enc setBytes:&count length:sizeof(count) atIndex:2];
    [enc dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(count+1,1,1)];
    [enc endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    check(cb.status==MTLCommandBufferStatusCompleted,cb.error.localizedDescription.UTF8String ?: "RNG command error");
    std::array<PtU4,keys.size()+1> words{};
    std::memcpy(words.data(),output.contents,sizeof(words));
    const auto& guard=words.back();
    check(guard.x==0x6d6d6d6d && guard.y==guard.x && guard.z==guard.x && guard.w==guard.x,
          "RNG tail sentinel changed");
    NSMutableArray* report=[NSMutableArray array];
    for (size_t i=0;i<keys.size();++i) {
        const auto& k=keys[i];
        const auto& w=words[i];
        const auto top=uint32_t(sample1D(k.pixel,k.sample,uint32_t(k.dimension),k.seed)*0x1p24);
        const auto hash=(uint64_t(w.y)<<32) | w.x;
        const float u=float(top)*0x1p-24f;
        check(hash==golden[i] && top==golden[i]>>40 && w.w==top && w.z==std::bit_cast<uint32_t>(u),
              "RNG vector "+std::to_string(i)+" expected "+hex64(golden[i]).UTF8String+
              " actual "+hex64(hash).UTF8String+" expected high24 "+std::to_string(top)+
              " actual "+std::to_string(w.w));
        [report addObject:@{@"pixel":hex64(k.pixel),@"sample":hex64(k.sample),@"dimension":@(k.dimension),
                            @"seed":hex64(k.seed),@"expected_hash":hex64(golden[i]),@"gpu_hash":hex64(hash),
                            @"cpu_high24":@(top),@"gpu_high24":@(w.w),@"gpu_uniform":@(std::bit_cast<float>(w.z))}];
    }
    return report;
}

RenderSettings settings(int width,int height,int depth,int spp) {
    RenderSettings s;
    s.width=width; s.height=height; s.maxDepth=depth; s.spp=spp; s.seed=9;
    s.integrator=Integrator::Bsdf; s.accel=Accel::Sah;
    return s;
}

PathSnapshot render(const Context& ctx,const Scene& scene,const RenderSettings& s,
                    std::initializer_list<uint32_t> batches={},bool raw=false) {
    PathFilm film(ctx,scene,s,123);
    if (batches.size()) {
        for (auto n:batches) film.run_batch(n);
    } else {
        for (uint32_t done=0;done<uint32_t(s.spp);) {
            uint32_t n=std::min(PathFilm::max_batch,uint32_t(s.spp)-done);
            film.run_batch(n); done+=n;
        }
    }
    auto result=film.snapshot(raw);
    check(result.generation==123 && result.spp==uint32_t(s.spp) &&
          result.errors==std::array<uint32_t,4>{},"Film sample/generation/error metadata differs");
    return result;
}

Scene matte_plane() {
    Scene s;
    s.camera={{0,0,2},{0,0,0},{0,1,0},20};
    s.environment={2,3,4};
    s.materials.push_back({{0.25,0.5,0.75},{}});
    s.primitives.push_back(Primitive::triangle({-5,-4,0},{5,-4,0},{0,6,0},0));
    return s;
}

NSDictionary* analytic(const Context& ctx,const char* label,const Scene& scene,int depth,Vec3 expected) {
    auto s=settings(11,7,depth,7);
    auto snap=render(ctx,scene,s,{4,3},true);
    double worst=0;
    for (int y=0;y<s.height;++y) for (int x=0;x<s.width;++x) {
        auto v=snap.film.mean(x,y);
        const size_t pixel=size_t(y)*s.width+x;
        check(snap.raw_counts.at(pixel)==uint32_t(s.spp),"analytic count mismatch");
        const double error=std::max({std::abs(v.x-expected.x),std::abs(v.y-expected.y),std::abs(v.z-expected.z)});
        // Every primary in this field of view sees the same surface. Lambert f*cos/pdf
        // reduces to the binary-exact albedo; finite float evaluation may round.
        if (!finite(v) || error>2e-6) {
            std::ostringstream out;
            out<<label<<" pixel "<<x<<","<<y<<" expected "<<expected.x<<","<<expected.y<<","<<expected.z
               <<" actual "<<v.x<<","<<v.y<<","<<v.z<<" tolerance 0.000002";
            throw std::runtime_error(out.str());
        }
        worst=std::max(worst,error);
    }
    return @{@"case":ns(label),@"size":@[@(s.width),@(s.height)],@"depth":@(depth),@"spp":@(snap.spp),
             @"ranges":@[@[@0,@4],@[@4,@7]],@"expected":rgb(expected),
             @"actual_last_pixel":rgb(snap.film.mean(s.width-1,s.height-1)),@"max_channel_error":@(worst)};
}

NSDictionary* accumulation_precision(const Context& ctx) {
    const auto pipeline = compute_pipeline(ctx, @"pt_accumulation_probe");
    // Three independent methods and one untouched tail record test the packed ABI.
    constexpr uint32_t methods = 3;
    std::array<PtFilmSum, methods + 1> states{};
    std::array<uint32_t, methods + 1> counts{};
    std::memset(&states.back(), 0x5a, sizeof(PtFilmSum));
    counts.back() = 0xdecafbad;
    const auto guard = states.back();
    auto sums = [ctx.device newBufferWithBytes:states.data() length:sizeof(states) options:MTLResourceStorageModeShared];
    auto nsamples = [ctx.device newBufferWithBytes:counts.data() length:sizeof(counts) options:MTLResourceStorageModeShared];
    check(sums && nsamples, "accumulation probe buffer allocation failed");
    NSArray<NSString*>* names = @[@"plain_float32", @"production_kahan", @"neumaier"];
    std::array<double, methods> gpu_ms{};
    std::array<bool, methods> has_timing{true,true,true};
    auto rows = [NSMutableArray array];
    uint32_t first = 0;
    // Bound each command's duration, including on hosted/virtual devices.
    constexpr uint32_t chunk = 250000;
    for (const uint32_t target : {1u, 7u, 4097u, 1000000u, 10000000u}) {
        while (first < target) {
            const auto end = std::min(first + chunk, target);
            for (uint32_t method = 0; method < methods; ++method) {
                @autoreleasepool {
                    auto cb = [ctx.queue commandBuffer];
                    auto encoder = [cb computeCommandEncoder];
                    check(encoder != nil, "accumulation probe command encoder unavailable");
                    const PtU4 params{first, end, method, 0};
                    [encoder setComputePipelineState:pipeline];
                    [encoder setBuffer:sums offset:0 atIndex:0];
                    [encoder setBuffer:nsamples offset:0 atIndex:1];
                    [encoder setBytes:&params length:sizeof(params) atIndex:2];
                    [encoder dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(4,1,1)];
                    [encoder endEncoding];
                    [cb commit];
                    [cb waitUntilCompleted];
                    check(cb.status == MTLCommandBufferStatusCompleted,
                          cb.error.localizedDescription.UTF8String ?: "accumulation probe command failed");
                    if (cb.GPUStartTime > 0 && cb.GPUEndTime > cb.GPUStartTime)
                        gpu_ms[method] += (cb.GPUEndTime - cb.GPUStartTime) * 1000;
                    else
                        has_timing[method] = false;
                }
            }
            first = end;
        }
        std::memcpy(states.data(), sums.contents, sizeof(states));
        std::memcpy(counts.data(), nsamples.contents, sizeof(counts));
        check(std::memcmp(&states.back(), &guard, sizeof(guard)) == 0 && counts.back() == 0xdecafbad,
              "accumulation probe tail guard changed");
        // Exact multiplicities, independent binary64 arithmetic; the constant's
        // binary32 representation is the sample actually sent through the GPU.
        const double n = target, flashes = (target + 1023u) / 1024u;
        const Vec3 reference{double(0.68f), (flashes * 65536.0 + (n-flashes) / 256.0) / n,
                             (16777216.0 + (n-1.0) * 0.5) / n};
        for (uint32_t method = 0; method < methods; ++method) {
            check(counts[method] == target, "accumulation probe GPU count mismatch");
            const auto& state = states[method];
            Vec3 total{state.high.x, state.high.y, state.high.z};
            if (method == 2) total = total + Vec3{state.correction.x, state.correction.y, state.correction.z};
            const auto mean = total / n;
            const Vec3 error{(mean.x-reference.x)/reference.x, (mean.y-reference.y)/reference.y,
                             (mean.z-reference.z)/reference.z};
            check(finite(error), "accumulation probe produced a nonfinite mean");
            if (method == 1)
                check(std::max({std::abs(error.x),std::abs(error.y),std::abs(error.z)}) <= 1e-6 &&
                      std::abs(mean.x-0.68)/0.68 <= 1e-5,
                      "production Kahan mean differs from independent reference at " + std::to_string(target) + " spp");
            if (method == 0 && target == 10000000)
                check(error.x < -0.05, "GPU plain float32 negative control did not reproduce the high-spp bias");
            [rows addObject:@{@"method":names[method], @"spp":@(counts[method]), @"reference_mean":rgb(reference),
                @"gpu_mean":rgb(mean), @"relative_error":rgb(error), @"constant_decimal_relative_error":@((mean.x-0.68)/0.68),
                @"cumulative_gpu_command_ms":has_timing[method] ? (id)@(gpu_ms[method]) : (id)NSNull.null}];
        }
    }
    return @{@"rows":rows, @"accumulator_bytes_per_pixel":@(sizeof(PtFilmSum)),
             @"film_bytes_per_pixel_including_count":@(PathFilm::bytes_per_pixel),
             @"diagnostic_counter_bytes":@(4*sizeof(uint32_t)), @"max_samples_per_probe_command":@(chunk)};
}

NSDictionary* batching(const Context& ctx) {
    const auto scene=makeScene("cornell");
    const auto s=settings(23,17,5,7);
    const auto one=render(ctx,scene,s,{7},true), uneven=render(ctx,scene,s,{1,2,4},true);
    const auto repeat=render(ctx,scene,s,{1,2,4},true);
    unsigned nonzero=0, dark=0;
    const size_t length=size_t(s.width)*s.height;
    for (const auto* variant:{&one,&uneven,&repeat})
        check(variant->raw_sums.size()==length && variant->raw_counts.size()==length,"raw Film extent wrong");
    for (size_t i=0;i<length;++i) {
        const PtFilmSum& sum=one.raw_sums[i];
        check(std::memcmp(&sum,&uneven.raw_sums[i],sizeof(sum))==0 &&
              std::memcmp(&sum,&repeat.raw_sums[i],sizeof(sum))==0 && one.raw_counts[i]==7 &&
              uneven.raw_counts[i]==7 && repeat.raw_counts[i]==7,
              "batch/repeat float sum or count mismatch at pixel "+std::to_string(i));
        if (sum.high.x>0 || sum.high.y>0 || sum.high.z>0) ++nonzero; else ++dark;
    }
    check(nonzero>1 && dark>1,"Cornell batch test lacks both sampled light and dark pixels");
    return @{@"size":@[@(s.width),@(s.height)],@"seed":@(s.seed),@"spp":@7,
             @"one_range":@[@0,@7],@"uneven_ranges":@[@[@0,@1],@[@1,@3],@[@3,@7]],
             @"repeat_same_seed":@YES,@"compared_sum_and_correction_bytes_per_pixel":@(sizeof(PtFilmSum)),
             @"identical_raw_pixels":@(length),@"lit_pixels":@(nonzero),
             @"dark_pixels":@(dark),@"last_pixel_raw_count":@(one.raw_counts.back())};
}

Vec3 film_mean(const Film& film) {
    Vec3 sum{};
    for (int y=0;y<film.height();++y) for (int x=0;x<film.width();++x)
        sum=sum+film.mean(x,y);
    return sum/double(film.width()*film.height());
}

NSDictionary* color_bleed(const Context& ctx,int side) {
    auto scene=makeScene("cornell");
    // Aim down at a small white floor patch beside each coloured wall. A light path
    // with a single reflection is achromatic; multiple reflections can pick up the wall.
    const double x=side*1.06;
    scene.camera={{x,0.03,0.75},{x,0,0.75},{0,0,-1},1};
    auto s=settings(7,5,1,256);
    Vec3 direct=film_mean(render(ctx,scene,s).film);
    s.maxDepth=5;
    Vec3 indirect=film_mean(render(ctx,scene,s).film)-direct;
    const Intersector accel(scene.primitives,Accel::Sah);
    PathStats stats{};
    Vec3 cpuDirect{},cpuIndirect{};
    for (int y=0;y<s.height;++y) for (int col=0;col<s.width;++col) {
        const uint64_t pixel=uint64_t(y)*s.width+col;
        for (int j=0;j<s.spp;++j) {
            const Ray ray=scene.camera.ray((col+sample1D(pixel,j,0,s.seed))/s.width,
                (y+sample1D(pixel,j,1,s.seed))/s.height,double(s.width)/s.height);
            const auto d=radiance(scene,&accel,ray,pixel,j,s.seed,1,Integrator::Bsdf,stats);
            cpuDirect=cpuDirect+d;
            cpuIndirect=cpuIndirect+(radiance(scene,&accel,ray,pixel,j,s.seed,5,Integrator::Bsdf,stats)-d);
        }
    }
    const unsigned paths=s.width*s.height*s.spp;
    cpuDirect=cpuDirect/paths; cpuIndirect=cpuIndirect/paths;
    auto colored=[side](Vec3 v){return side<0 ? v.x>1.2*v.y : v.y>1.2*v.x;};
    if (!(direct.x>0 && direct.x==direct.y && direct.y==direct.z && colored(indirect) && colored(cpuIndirect))) {
        std::ostringstream out;
        out<<"Cornell floor side "<<side<<" direct "<<direct.x<<","<<direct.y<<","<<direct.z
           <<" indirect "<<indirect.x<<","<<indirect.y<<","<<indirect.z<<" CPU indirect "
           <<cpuIndirect.x<<","<<cpuIndirect.y<<","<<cpuIndirect.z;
        throw std::runtime_error(out.str());
    }
    return @{@"floor_side":side<0 ? @"left" : @"right",@"seed":@(s.seed),@"spp":@(s.spp),
             @"sample_range":@[@0,@(s.spp)],@"paths_per_depth":@(paths),@"depths":@[@1,@5],
             @"cpu_direct":rgb(cpuDirect),@"gpu_direct":rgb(direct),
             @"cpu_indirect":rgb(cpuIndirect),@"gpu_indirect":rgb(indirect)};
}

} // namespace

int film_checks(const pt::metal::Context& ctx) {
    NSMutableDictionary* report=[@{@"backend":@"metal",@"source_sha":@PT_SHA,@"configuration":@PT_CONFIG,
        @"device":ctx.device.name,@"registry_id":@(ctx.device.registryID),@"operation":@"film_checks",
        @"library":ns(ctx.library_path),@"os":NSProcessInfo.processInfo.operatingSystemVersionString} mutableCopy];
    NSMutableArray* cases=[NSMutableArray array];
    report[@"analytic_cases"]=cases;
    int status=0;
    try {
        report[@"rng_vectors"]=rng_check(ctx);
        report[@"accumulation_precision"]=accumulation_precision(ctx);
        auto s=matte_plane();
        [cases addObject:analytic(ctx,"Lambert times constant environment",s,1,{0.5,1.5,3})];
        s.materials[0].color={};
        [cases addObject:analytic(ctx,"zero albedo with bright environment",s,3,{})];
        s.primitives.clear();
        [cases addObject:analytic(ctx,"environment miss at depth zero",s,0,{2,3,4})];
        addRectangleLight(s,{-4,-4,0},{8,0,0},{0,8,0},{5,7,11});
        [cases addObject:analytic(ctx,"front emitter at depth zero",s,0,{5,7,11})];
        s.camera.eye.z=-2;
        [cases addObject:analytic(ctx,"back of emitter at depth zero",s,0,{})];
        report[@"batch_comparison"]=batching(ctx);
        report[@"cornell_floor"]=@[color_bleed(ctx,-1),color_bleed(ctx,1)];
        report[@"ok"]=@YES;
    } catch (const std::exception& error) {
        report[@"error"]=ns(error.what()); report[@"ok"]=@NO; status=1;
    }
    NSError* error=nil;
    NSData* data=[NSJSONSerialization dataWithJSONObject:report options:NSJSONWritingSortedKeys error:&error];
    if (!data) throw std::runtime_error(error.localizedDescription.UTF8String ?: "film report JSON failed");
    std::fwrite(data.bytes,1,data.length,stdout);
    std::putchar('\n');
    return status;
}
