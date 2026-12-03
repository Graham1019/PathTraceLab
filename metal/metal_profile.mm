#include "metal_profile.hpp"
#include "pt_version.hpp"

#include <algorithm>
#include <cerrno>
#include <chrono>
#include <cmath>
#include <cstdlib>
#include <filesystem>
#include <stdexcept>
#include <system_error>
#include <vector>
#include <sys/stdio.h>

namespace pt::metal {
namespace {
namespace fs=std::filesystem;
using Clock=std::chrono::steady_clock;

void require(bool ok,const char* message) {
    if (!ok) throw std::runtime_error(message);
}

double milliseconds(Clock::time_point start) {
    return std::chrono::duration<double,std::milli>(Clock::now()-start).count();
}

void check_command(id<MTLCommandBuffer> cmd) {
    if (cmd.status!=MTLCommandBufferStatusCompleted)
        throw std::runtime_error(cmd.error.localizedDescription.UTF8String ?: "Metal workload did not complete");
}

double gpu_interval(id<MTLCommandBuffer> cmd) {
    double a=cmd.GPUStartTime,b=cmd.GPUEndTime;
    return std::isfinite(a) && std::isfinite(b) && a>0 && b>a ? (b-a)*1000.0 : -1.0;
}

struct Offscreen {
    id<MTLRenderPipelineState> pipeline;
    id<MTLTexture> texture;
    MTLRenderPassDescriptor* pass;
    MTLRenderPipelineReflection* reflection;
};

Offscreen make_target(const Context& ctx,const PathFilm& film,bool reflect) {
    MTLRenderPipelineDescriptor* desc=[MTLRenderPipelineDescriptor new];
    desc.label=@"PathTraceLab fullscreen Film display";
    desc.vertexFunction=[ctx.library newFunctionWithName:@"pt_fullscreen"];
    desc.fragmentFunction=[ctx.library newFunctionWithName:@"pt_film_display"];
    desc.colorAttachments[0].pixelFormat=MTLPixelFormatBGRA8Unorm;
    require(desc.vertexFunction && desc.fragmentFunction,"display entry points missing");
    NSError* error=nil;
    MTLAutoreleasedRenderPipelineReflection reflection=nil;
    auto pipeline=[ctx.device newRenderPipelineStateWithDescriptor:desc
        options:reflect ? MTLPipelineOptionBindingInfo : MTLPipelineOptionNone
        reflection:reflect ? &reflection : nullptr error:&error];
    if (!pipeline) throw std::runtime_error(error.localizedDescription.UTF8String ?: "create offscreen display pipeline");
    auto format=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
        width:film.width() height:film.height() mipmapped:NO];
    format.usage=MTLTextureUsageRenderTarget;
    format.storageMode=MTLStorageModePrivate;
    format.hazardTrackingMode=MTLHazardTrackingModeTracked;
    auto tex=[ctx.device newTextureWithDescriptor:format];
    require(tex!=nil,"create offscreen display target");
    tex.label=@"BGRA8Unorm resolved Film";
    MTLRenderPassDescriptor* pass=[MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture=tex;
    pass.colorAttachments[0].loadAction=MTLLoadActionDontCare;
    pass.colorAttachments[0].storeAction=MTLStoreActionStore;
    return {pipeline,tex,pass,reflection};
}

void encode_display(id<MTLCommandBuffer> cmd,const Offscreen& target,const PathFilm& film,double exposure) {
    auto encoder=[cmd renderCommandEncoderWithDescriptor:target.pass];
    require(encoder!=nil,"encode offscreen display pass");
    encoder.label=@"Resolve float HDR and encode display RGB";
    [encoder setRenderPipelineState:target.pipeline];
    film.encode_display(encoder,exposure);
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];
}

NSDictionary* display_sample(const Context& ctx,const Offscreen& target,const PathFilm& film,double ev) {
    auto begin=Clock::now();
    auto cb=[ctx.queue commandBuffer];
    require(cb!=nil,"allocate isolated display command buffer");
    cb.label=@"Display only, no trace, readback or present";
    encode_display(cb,target,film,ev);
    double encode=milliseconds(begin);
    auto submit=Clock::now();
    [cb commit];
    double submitMs=milliseconds(submit);
    [cb waitUntilCompleted];
    check_command(cb);
    return @{@"cpu_encode_ms":@(encode),@"cpu_submit_ms":@(submitMs),@"gpu_display_cb_ms":@(gpu_interval(cb)),
             @"wall_ms":@(milliseconds(begin))};
}

struct TemporaryDirectory {
    fs::path path;
    explicit TemporaryDirectory(const fs::path& parent) {
        std::string pattern=(parent/".pt-metal-capture-XXXXXX").string();
        if (!mkdtemp(pattern.data())) throw std::system_error(errno,std::generic_category(),"create capture staging");
        path=pattern;
    }
    ~TemporaryDirectory() {
        std::error_code ignored;
        fs::remove_all(path,ignored); // Only the private directory created by this invocation.
    }
};

struct CaptureScope {
    MTLCaptureManager* manager;
    bool active=false;
    ~CaptureScope() { stop(); }
    void stop() {
        if (active) { [manager stopCapture]; active=false; }
    }
};

NSArray* bindings(NSArray<id<MTLBinding>>* source) {
    NSMutableArray* result=[NSMutableArray array];
    for (id<MTLBinding> b in source)
        [result addObject:@{@"index":@(b.index),@"name":b.name ?: @"",@"type":@(b.type),
                            @"access":@(b.access),@"used":@(b.used)}];
    return result;
}

NSDictionary* verify_pixels(const PathSnapshot& snapshot,id<MTLBuffer> bytes,NSUInteger stride) {
    auto expected=snapshot.film.display(0);
    auto* src=static_cast<const uint8_t*>(bytes.contents);
    require(src!=nullptr,"captured display readback has no contents");
    int width=snapshot.film.width(),height=snapshot.film.height();
    unsigned maxDiff=0; uint64_t bad=0;
    NSMutableArray* probes=[NSMutableArray array];
    for (int y=0;y<height;++y) for (int x=0;x<width;++x) {
        const uint8_t* p=src+y*stride+x*4;
        const uint8_t* ref=expected.data()+3*(size_t(y)*width+x);
        unsigned d=255u-p[3];
        for (int c=0;c<3;++c) d=std::max(d,unsigned(std::abs(int(p[2-c])-int(ref[c]))));
        maxDiff=std::max(maxDiff,d); bad+=d>1;
        if ((!x&&!y)||(x==width/2&&y==height/2)||(x==width-1&&y==height-1))
            [probes addObject:@{@"xy":@[@(x),@(y)],@"actual_rgb":@[@(p[2]),@(p[1]),@(p[0])],
                                @"expected_rgb":@[@(ref[0]),@(ref[1]),@(ref[2])]}];
    }
    if (bad) throw std::runtime_error("captured display disagrees with CPU Film::display at "+
        std::to_string(bad)+" pixels, max channel error "+std::to_string(maxDiff));
    return @{@"reference":@"separate linear GPU Film snapshot, CPU Film::display at EV 0",
             @"pixels":@(uint64_t(width)*height),@"max_channel_error":@(maxDiff),@"tolerance_codes":@1,
             @"probes":probes};
}

NSDictionary* inventory(const fs::path& path) {
    uint64_t entries=0,bytes=0;
    if (fs::is_regular_file(path)) { entries=1; bytes=fs::file_size(path); }
    else if (fs::is_directory(path)) {
        for (const auto& entry:fs::recursive_directory_iterator(path)) {
            if (fs::is_regular_file(entry.symlink_status())) { ++entries; bytes+=entry.file_size(); }
        }
    }
    require(entries>0 && bytes>0,"Metal stopped capture but no populated GPU trace document was found");
    return @{@"regular_files":@(entries),@"total_bytes":@(bytes)};
}
} // namespace

NSDictionary* profile_display(const Context& context,const PathFilm& film,double exposure) {
    auto setupStart=Clock::now();
    auto target=make_target(context,film,false);
    const double setup=milliseconds(setupStart);
    auto first=display_sample(context,target,film,exposure);
    NSMutableArray *warmup=[NSMutableArray array],*samples=[NSMutableArray array];
    for (int i=0;i<2;++i) [warmup addObject:display_sample(context,target,film,exposure)];
    std::vector<double> gpu;
    for (int i=0;i<7;++i) {
        auto sample=display_sample(context,target,film,exposure);
        [samples addObject:sample];
        double ms=[sample[@"gpu_display_cb_ms"] doubleValue];
        if (ms>0) gpu.push_back(ms);
    }
    std::sort(gpu.begin(),gpu.end());
    double median=-1,p95=-1;
    if (!gpu.empty()) {
        median=(gpu[(gpu.size()-1)/2]+gpu[gpu.size()/2])*0.5;
        p95=gpu[size_t(std::ceil(0.95*gpu.size()))-1];
    }
    return @{@"method":@"isolated render command buffer; offscreen BGRA8Unorm, no trace, copy, capture or present",
        @"drawable_pixels":@[@(film.width()),@(film.height())],@"spp":@(film.submitted_spp()),
        @"exposure_ev":@(exposure),@"pipeline_and_texture_setup_ms":@(setup),@"first_display":first,
        @"additional_warmups":warmup,@"warm_samples":samples,@"gpu_valid_samples":@(gpu.size()),
        @"gpu_display_cb_ms":@(median),@"gpu_display_cb_p95_ms":@(p95)};
}

NSDictionary* capture_frame(const Context& context,const Scene& scene,const RenderSettings& settings,const fs::path& requested) {
    const fs::path out=fs::absolute(requested);
    require(out.extension()==".gputrace","capture destination must end in .gputrace");
    require(!fs::exists(fs::symlink_status(out)),"capture destination exists; choose a new path");
    require(settings.spp>0,"capture requires a positive sample target");
    MTLCaptureManager* manager=MTLCaptureManager.sharedCaptureManager;
    require(!manager.isCapturing,"this process already has an active Metal capture");
    require([manager supportsDestination:MTLCaptureDestinationGPUTraceDocument],
        "Metal runtime does not support GPU trace document capture in this process; launch with MTL_CAPTURE_ENABLED=1");
    fs::create_directories(out.parent_path());
    TemporaryDirectory stage(out.parent_path());
    const fs::path trace=stage.path/"workload.gputrace";
    auto contextFilm=PathFilm(context,scene,settings,1);
    auto target=make_target(context,contextFilm,true);
    const NSUInteger width=contextFilm.width(),height=contextFilm.height(),stride=(width*4+255)&~NSUInteger(255);
    auto bytes=[context.device newBufferWithLength:stride*height
        options:MTLResourceStorageModeShared | MTLResourceHazardTrackingModeTracked];
    require(bytes!=nil,"allocate capture display readback");
    bytes.label=@"Captured display bytes";
    const uint32_t spp=uint32_t(settings.spp);
    while (spp-contextFilm.submitted_spp()>PathFilm::max_batch) contextFilm.run_batch(PathFilm::max_batch);
    const uint32_t first=contextFilm.submitted_spp(),batch=spp-first;
    auto spec=[MTLCaptureDescriptor new];
    spec.captureObject=context.queue;
    spec.destination=MTLCaptureDestinationGPUTraceDocument;
    spec.outputURL=[NSURL fileURLWithFileSystemRepresentation:trace.c_str() isDirectory:NO relativeToURL:nil];
    NSError* error=nil;
    CaptureScope capture{manager};
    if (![manager startCaptureWithDescriptor:spec error:&error]) {
        NSString* detail=[NSString stringWithFormat:@"start Metal capture (%@, %ld): %@",
            error.domain ?: @"unknown domain",(long)error.code,error.localizedDescription ?: @"unknown error"];
        throw std::runtime_error(detail.UTF8String);
    }
    capture.active=true;
    auto cb=[context.queue commandBuffer]; // Capture only commands created after startCapture.
    require(cb!=nil,"allocate captured command buffer");
    cb.label=@"MT5 path trace → Film display → BGRA readback";
    contextFilm.encode_trace(cb,first,batch);
    encode_display(cb,target,contextFilm,0);
    auto blit=[cb blitCommandEncoder];
    require(blit!=nil,"encode capture readback");
    blit.label=@"Read completed offscreen display target";
    [blit copyFromTexture:target.texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
               sourceSize:MTLSizeMake(width,height,1) toBuffer:bytes destinationOffset:0
    destinationBytesPerRow:stride destinationBytesPerImage:stride*height];
    [blit endEncoding];
    [cb commit]; [cb waitUntilCompleted]; check_command(cb);
    capture.stop();
    auto contents=inventory(trace);
    // Additional linear reference readback occurs after stopCapture and outside all timing samples.
    auto snapshot=contextFilm.snapshot();
    auto verification=verify_pixels(snapshot,bytes,stride);
    auto state=contextFilm.capture_state();
    if (renamex_np(trace.c_str(),out.c_str(),RENAME_EXCL)!=0)
        throw std::system_error(errno,std::generic_category(),"publish new GPU trace document");
    return @{@"source_sha":@PT_SHA,@"configuration":@PT_CONFIG,@"backend":@"metal",
        @"device":context.device.name,@"registry_id":@(context.device.registryID),
        @"destination":@"MTLCaptureDestinationGPUTraceDocument",@"path":@(out.c_str()),@"document":contents,
        @"captured_command_buffer":cb.label,@"command_completed":@YES,@"present":@NO,
        @"captured_gpu_total_cb_ms":@(gpu_interval(cb)),@"timing_scope":@"capture-instrumented trace+render+blit total",
        @"sample_first":@(first),@"sample_end":@(spp),@"width":@(width),@"height":@(height),@"scene":@(settings.scene.c_str()),
        @"trace_runtime_state":state,@"display_pipeline":target.pipeline.label ?: @"",
        @"display_fragment":@"pt_film_display",@"display_fragment_bindings":bindings(target.reflection.fragmentBindings),
        @"target_label":target.texture.label,@"target_pixel_format":@(target.texture.pixelFormat),
        @"readback_buffer_label":bytes.label,@"readback_bytes":@(bytes.length),@"bytes_per_row":@(stride),
        @"display_verification":verification,@"ide_replay":@"not run by this command"};
}
} // namespace pt::metal
