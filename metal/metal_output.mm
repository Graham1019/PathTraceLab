#include "metal_output.hpp"
#include "pt_version.hpp"
#include <stdexcept>

namespace pt::metal {
NSMutableDictionary* film_metadata(const Context& ctx,const RenderSettings& s,const PathSnapshot& frame,double exposure) {
    const char* const estimators[] = {"bsdf","nee","mis","albedo","normal","depth"};
    const char* const accelerators[] = {"brute","equal","sah"};
    return [@{@"backend":@"metal", @"source_sha":@PT_SHA, @"configuration":@PT_CONFIG,
        @"device":ctx.device.name, @"scene":@(s.scene.c_str()), @"seed":@(s.seed),
        @"generation":@(frame.generation), @"spp":@(frame.spp), @"target_spp":@(s.spp),
        @"width":@(s.width), @"height":@(s.height), @"max_depth":@(s.maxDepth),
        @"integrator":@(estimators[static_cast<int>(s.integrator)]),
        @"accel":@(accelerators[static_cast<int>(s.accel)]), @"time_ms":@(s.timeMs),
        @"yaw":@(s.yaw), @"pitch":@(s.pitch), @"zoom":@(s.zoom), @"gallery_roughness":@(s.galleryRoughness),
        @"display_exposure_ev":@(exposure), @"path_samples":@(uint64_t(s.width)*s.height*frame.spp),
        @"nonfinite_count":@(frame.errors[2]), @"readback_wall_ms":@(frame.readback_ms),
        @"cpu_resolve_ms":@(frame.resolve_cpu_ms), @"accumulation":@"float32-linear-rgb", @"summation":@"kahan"} mutableCopy];
}

void save_snapshot(const PathSnapshot& frame, const ExportPlan& output, NSDictionary* fields, double exposure) {
    NSError* error = nil;
    NSData* data = [NSJSONSerialization dataWithJSONObject:fields options:NSJSONWritingSortedKeys error:&error];
    if (!data) throw std::runtime_error(error.localizedDescription.UTF8String ?: "cannot encode Metal metadata");
    saveFilm(frame.film,output,std::string(static_cast<const char*>(data.bytes),data.length),exposure);
}
}
