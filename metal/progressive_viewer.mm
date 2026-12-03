#include "progressive_viewer.hpp"
#include "path_film.hpp"
#include "pt_version.hpp"
#include "window_receipt.hpp"
#include "interaction.hpp"
#include "lifecycle_checks.hpp"
#include "metal_output.hpp"

#import <AppKit/AppKit.h>
#import <MetalKit/MetalKit.h>
#import <QuartzCore/CAMetalLayer.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <iostream>
#include <fstream>
#include <future>
#include <optional>
#include <cmath>
#include <memory>
#include <stdexcept>

namespace {
using namespace pt;
using namespace pt::metal;
using Clock = std::chrono::steady_clock;

void require(bool condition, const char *message) {
    if (!condition) throw std::runtime_error(message);
}

struct Receipt {
    std::atomic<bool> called{false};
    std::atomic<double> time{0};
};

struct Work {
    uint64_t generation;
    uint32_t first, spp;
    bool trace = false, presentedToLayer = false;
    double exposure = 0;
    id<CAMetalDrawable> drawable;
    id<MTLCommandBuffer> command;
    id<MTLBuffer> status, pixels;
    NSUInteger stride = 0;
    std::shared_ptr<Receipt> presented = std::make_shared<Receipt>();
    Clock::time_point sent;
};

struct Export {
    ExportPlan output;
    RenderSettings settings;
    uint64_t generation;
    uint32_t spp;
    double exposure;
};

struct Viewer {
    Context context;
    RenderSettings settings;
    id<MTLRenderPipelineState> display;
    NSURL *evidence = nil; // MT2 framebuffer calibration only
    NSPanel *controls = nil;
    __weak NSWindow *window = nil;
    __weak NSView *cover = nil;
    std::unique_ptr<PathFilm> film;
    RenderSettings filmSettings;
    struct RecoveryFrame {
        RenderSettings settings;
        std::shared_ptr<const PathSnapshot> snapshot;
    };
    std::optional<RecoveryFrame> recovery;
    std::optional<CGSize> allocationFailedAt;
    std::string drawableIssue;
    bool waitingForDrawable=false, sizeChangePending=false;
    std::unique_ptr<Work> work;
    std::unique_ptr<LifecycleChecks> lifecycle;
    std::filesystem::path lifecycleDir;
    uint64_t request = 1, generation = 0, published = 0, stale = 0, allocations = 0;
    uint64_t completions = 0, maxLive = 0, maxFlight = 0, maxBytes = 0;
    uint32_t spp = 0, submissions = 0;
    std::array<uint32_t,4> errors{};
    bool paused = false, closing = false, passed = false, displayDirty = true;
    bool diagnostics = false;
    double exposure = 0;
    std::string failure, message;
    std::ofstream eventLog;
    std::optional<Export> saving;
    std::future<PathSnapshot> reading;
    std::future<void> writing;
    enum class Test { Start, Pausing, Resumed } test = Test::Start;
    uint32_t pausedSpp = 0, pausedSubmissions = 0, pauseTicks = 0;
    Clock::time_point pauseStart;

    void log(const char *event, uint64_t gen, uint32_t first=0, uint32_t end=0) {
        if (!diagnostics) return;
        std::ostream &stream = eventLog.is_open() ? static_cast<std::ostream&>(eventLog) : std::clog;
        stream << "{\"event\":\"" << event << "\",\"request\":" << request
               << ",\"generation\":" << gen << ",\"published_generation\":" << published
               << ",\"sample_first\":" << first << ",\"sample_end\":" << end
               << ",\"stale_drops\":" << stale << "}\n";
        stream.flush();
        if (!stream.good() && failure.empty()) failure="could not write Metal diagnostic event log";
    }

    void title(NSWindow *owner) const {
        const RenderSettings *shown=&settings;
        auto shownGeneration=request;
        auto shownSpp=spp;
        if (!drawableIssue.empty()) {
            if (film && film->submitted_spp()) {
                shown=&filmSettings;
                shownGeneration=generation;
                // Only report retired samples in the title, even if Save is queued at the next boundary.
                shownSpp=work ? work->first : film->submitted_spp();
            } else if (recovery) {
                shown=&recovery->settings;
                shownGeneration=recovery->snapshot->generation;
                shownSpp=recovery->snapshot->spp;
            }
        }
        NSString *label = [NSString stringWithFormat:@"PathTraceLab · Metal · %@ · %@ · G%llu · %u spp · %d×%d · nonfinite %u%@",
            context.device.name, @(shown->scene.c_str()), (unsigned long long)shownGeneration, shownSpp,
            shown->width, shown->height, errors[2], paused ? @" · Paused" : @""];
        owner.title=drawableIssue.empty() ? label : [label stringByAppendingFormat:@" · %@",@(drawableIssue.c_str())];
        if (controls) update_controls(controls,settings,exposure,paused,
            [NSString stringWithFormat:@"%u spp · G%llu%@%@%@%@",shownSpp,(unsigned long long)shownGeneration,
             message.empty() ? @"" : @" · ",@(message.c_str()),
             drawableIssue.empty() ? @"" : @" · ",@(drawableIssue.c_str())]);
    }

    void invalidate(const char *reason) {
        ++request;
        spp=0;
        displayDirty=true;
        cover.hidden=NO;
        log(reason,request);
        title(window);
    }

    void suspend(const std::string &reason) {
        if (drawableIssue==reason) return;
        drawableIssue=reason;
        displayDirty=true;
        cover.hidden=NO;
        log("drawable-suspended",generation);
        title(window);
    }

    void allocation_failed(CGSize size,const std::exception &error) {
        waitingForDrawable=false;
        allocationFailedAt=size;
        suspend(std::string("Allocation failed; resize to retry. ")+error.what());
    }

    bool size(CGSize size) {
        if (size.width==0 || size.height==0) {
            waitingForDrawable=false;
            suspend("Waiting for a nonempty drawable.");
            return false;
        }
        // Mac2 and Apple3+ support 16K 2D textures. Use a conservative 8K cap
        // on earlier families. Check floating input before conversion or multiplication.
        const int axis=[context.device supportsFamily:MTLGPUFamilyMac2] ||
                       [context.device supportsFamily:MTLGPUFamilyApple3] ? 16384 : 8192;
        if (!std::isfinite(size.width) || !std::isfinite(size.height) ||
            size.width<1 || size.height<1 || size.width>axis || size.height>axis ||
            size.width!=std::floor(size.width) || size.height!=std::floor(size.height) ||
            size.width*size.height>16777216) {
            waitingForDrawable=false;
            allocationFailedAt.reset();
            suspend("Drawable too large or invalid. Resize to resume; Save keeps the last Film.");
            return false;
        }
        if (allocationFailedAt && CGSizeEqualToSize(size,*allocationFailedAt)) return false;
        allocationFailedAt.reset();
        if (!waitingForDrawable && !drawableIssue.empty()) {
            drawableIssue.clear();
            displayDirty=true;
            log("drawable-recovered",generation);
            title(window);
        }
        const int w=static_cast<int>(size.width), h=static_cast<int>(size.height);
        if (w!=settings.width || h!=settings.height) {
            sizeChangePending=true;
            settings.width=w; settings.height=h;
            invalidate("drawable-size");
        }
        return true;
    }

    void togglePause(NSWindow *owner) {
        paused=!paused;
        log(paused ? "pause" : "resume",request,spp,spp);
        title(owner);
    }

    void orbit(double dx,double dy) {
        if (!dx && !dy) return;
        settings.yaw=std::remainder(settings.yaw-dx*0.007,6.283185307179586);
        settings.pitch=std::clamp(settings.pitch+dy*0.007,-1.35,1.35);
        invalidate("orbit");
    }
    void zoom(double delta) {
        double distance=std::clamp(settings.zoom*std::pow(0.88,delta),0.3,3.0);
        if (distance==settings.zoom) return;
        settings.zoom=distance;
        invalidate("zoom");
    }
};

id<MTLRenderPipelineState> display_pipeline(const Context &context) {
    MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
    desc.label = @"progressive Film display";
    desc.vertexFunction = [context.library newFunctionWithName:@"pt_fullscreen"];
    desc.fragmentFunction = [context.library newFunctionWithName:@"pt_film_display"];
    require(desc.vertexFunction && desc.fragmentFunction,"missing Film display shader");
    desc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    NSError *error = nil;
    auto pipeline = [context.device newRenderPipelineStateWithDescriptor:desc error:&error];
    if (!pipeline) throw std::runtime_error(error.localizedDescription.UTF8String ?: "create Film display");
    return pipeline;
}

void capture_drawable(Viewer &v, Work &work, id<CAMetalDrawable> drawable) {
    const NSUInteger w = drawable.texture.width, h = drawable.texture.height;
    work.stride = (w*4 + 255) & ~NSUInteger(255);
    work.pixels = [v.context.device newBufferWithLength:work.stride*h options:MTLResourceStorageModeShared];
    require(work.pixels != nil,"allocate drawable verification buffer");
    auto copy = [work.command blitCommandEncoder];
    require(copy != nil,"allocate drawable verification encoder");
    [copy copyFromTexture:drawable.texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
               sourceSize:MTLSizeMake(w,h,1) toBuffer:work.pixels destinationOffset:0
    destinationBytesPerRow:work.stride destinationBytesPerImage:work.stride*h];
    [copy endEncoding];
    auto receipt = work.presented;
    [drawable addPresentedHandler:^(id<MTLDrawable> shown) {
        receipt->time.store(shown.presentedTime);
        receipt->called.store(true);
    }];
}

bool same_size(const PathFilm &film, CGSize size) {
    return size.width == film.width() && size.height == film.height();
}

void submit(Viewer &v, MTKView *view) {
    if (v.work || v.reading.valid() || v.closing || !view.window.visible || view.window.miniaturized ||
        !v.size(view.drawableSize)) return;
    MTLRenderPassDescriptor *pass=view.currentRenderPassDescriptor;
    id<CAMetalDrawable> drawable=view.currentDrawable;
    if (!pass || !drawable) {
        v.waitingForDrawable=true;
        v.suspend("Waiting for a Metal drawable; Save keeps the last Film.");
        return;
    }
    if (v.waitingForDrawable) {
        v.waitingForDrawable=false;
        v.size(view.drawableSize);
    }
    if (drawable.texture.width!=view.drawableSize.width || drawable.texture.height!=view.drawableSize.height)
        return; // A drawable from before a resize must never stretch the camera projection.
    if (!v.film || v.generation!=v.request) {
        // No work or readback owns this Film. Preserve completed pixels across
        // a resize without ever holding two generations of private GPU buffers.
        try {
            if (v.film && v.film->submitted_spp() && v.sizeChangePending) {
                v.recovery=Viewer::RecoveryFrame{v.filmSettings,std::make_shared<PathSnapshot>(v.film->snapshot())};
            }
            v.film.reset();
            auto scene=makeScene(v.settings.scene,v.settings.galleryRoughness);
            scene.camera=orbitCamera(scene.camera,v.settings);
            if (v.lifecycle && v.lifecycle->take_allocation_failure()) throw std::bad_alloc();
            v.film=std::make_unique<PathFilm>(v.context,scene,v.settings,v.request);
        } catch (const std::exception &error) {
            v.allocation_failed(view.drawableSize,error);
            return;
        }
        v.sizeChangePending=false;
        v.filmSettings=v.settings;
        v.generation=v.request;
        ++v.allocations;
        v.maxLive=std::max(v.maxLive,uint64_t(bool(v.film)));
        v.maxBytes=std::max(v.maxBytes,uint64_t(v.film->storage_bytes()));
        v.log("allocate",v.generation);
    }
    const uint32_t first=v.film->submitted_spp(), target=uint32_t(v.settings.spp);
    uint32_t batch=!v.paused && first<target ? std::min(v.evidence?4u:1u,target-first) : 0u;
    if (!batch && !v.displayDirty) return;
    auto work=std::make_unique<Work>();
    work->generation=v.generation;
    work->first=first;
    work->spp=first+batch;
    work->trace=batch!=0;
    work->exposure=v.exposure;
    work->drawable=drawable;
    try {
        work->command=[v.context.queue commandBuffer];
        require(work->command != nil,"create trace/display command");
        work->command.label=@"progressive trace → display → status";
        if (batch) v.film->encode_trace(work->command,first,batch);
        auto render = [work->command renderCommandEncoderWithDescriptor:pass];
        require(render != nil,"create Film display encoder");
        [render setRenderPipelineState:v.display];
        v.film->encode_display(render,v.exposure);
        [render drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [render endEncoding];
        work->status = v.film->encode_error_status(work->command);
        if (v.evidence && work->spp == target) capture_drawable(v,*work,drawable);
    } catch (const std::exception &error) {
        // None of the encoded writes were submitted. Restore the previous sample
        // boundary so a retained Film remains readable after an encoder allocation failure.
        v.film->discard_uncommitted_trace(work->command,first);
        v.allocation_failed(view.drawableSize,error);
        return;
    }
    // Present only after completion and the main-thread identity check in poll().
    work->sent = Clock::now();
    [work->command commit];
    v.log(work->trace ? "submit" : "display",work->generation,first,work->spp);
    if (work->trace) ++v.submissions;
    v.work=std::move(work);
    v.maxFlight=std::max(v.maxFlight,uint64_t(bool(v.work)));
    v.displayDirty=false;
}

void save_bytes(NSData *bytes, NSURL *dir, NSString *name) {
    NSError *error = nil;
    if (!bytes || ![bytes writeToURL:[dir URLByAppendingPathComponent:name] options:NSDataWritingAtomic error:&error])
        throw std::runtime_error(error.localizedDescription.UTF8String ?: "cannot save viewer evidence");
}

void verify_final(Viewer &v, MTKView *view, Work &work) {
    const int w=v.film->width(), h=v.film->height();
    const auto snapshot = v.film->snapshot(true);
    require(snapshot.generation==work.generation && snapshot.spp==work.spp, "Film snapshot identity mismatch");
    require(snapshot.raw_counts.size()==size_t(w)*h &&
        std::all_of(snapshot.raw_counts.begin(),snapshot.raw_counts.end(),[&](uint32_t n){return n==work.spp;}),
        "final per-pixel sample count mismatch");
    auto expected = snapshot.film.display(v.exposure);
    auto *raw = static_cast<const uint8_t *>(work.pixels.contents);
    NSBitmapImageRep *image = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:nullptr pixelsWide:w pixelsHigh:h
        bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace
        bytesPerRow:w*4 bitsPerPixel:32];
    require(image.bitmapData && raw,"inaccessible completed drawable pixels");
    auto *rgba = image.bitmapData;
    unsigned maxError=0, failures=0, bright=0;
    for (int y=0; y<h; ++y) {
        for (int x=0; x<w; ++x) {
            size_t i=size_t(y)*w+x;
            const uint8_t *p=raw+y*work.stride+x*4;
            unsigned difference=unsigned(255-p[3]);
            for (int c=0; c<3; ++c) {
                rgba[4*i+c]=p[2-c];
                difference=std::max(difference,unsigned(std::abs(int(p[2-c])-int(expected[3*i+c]))));
            }
            rgba[4*i+3]=p[3];
            maxError=std::max(maxError,difference);
            failures += difference>1;
            bright += std::max({p[0],p[1],p[2]})>128;
        }
    }
    save_bytes([image representationUsingType:NSBitmapImageFileTypePNG properties:@{}],v.evidence,@"mt2-cornell.png");
    const double presented=work.presented->time.load();
    const BOOL capture_window = [NSProcessInfo.processInfo.environment[@"PT_CAPTURE_OWN_WINDOW"] isEqualToString:@"1"];
    NSDictionary *composited = presented>0 && !capture_window ? @{} :
        verify_composited_window(view,v.evidence,work.pixels,work.stride,w,h,presented>0);
    NSDictionary *report=@{@"source_sha":@PT_SHA,@"configuration":@PT_CONFIG,@"backend":@"metal",
        @"device":v.context.device.name,@"scene":@"cornell",@"integrator":@"bsdf",@"seed":@(v.settings.seed),
        @"max_depth":@(v.settings.maxDepth),@"drawable_pixels":@[@(w),@(h)],@"generation":@(work.generation),
        @"paused_spp":@(v.pausedSpp),@"paused_timer_checks":@(v.pauseTicks),@"resumed_spp":@(work.spp),
        @"spp":@(work.spp),@"trace_submissions":@(v.submissions),@"max_inflight_trace_display":@1,
        @"film_bytes":@(v.film->storage_bytes()),@"exposure_ev":@(v.exposure),@"gpu_errors":@[@(v.errors[0]),@(v.errors[1]),@(v.errors[2]),@(v.errors[3])],
        @"presented_time_s":@(presented),@"composited_window":composited,
        @"capture":@"mt2-cornell.png", @"capture_content":@"BGRA8 drawable after Metal display pass",
        @"cpu_reference":@"explicit linear Film snapshot and CPU Film::display",
        @"pixels_checked":@(uint64_t(w)*h),@"bright_pixels":@(bright),@"max_channel_error":@(maxError),
        @"tolerance_codes":@1,@"failed_pixels":@(failures),@"passed":@(failures==0 && bright>0)};
    save_bytes([NSJSONSerialization dataWithJSONObject:report options:NSJSONWritingPrettyPrinted error:nullptr],
               v.evidence,@"mt2-progressive.json");
    require(failures==0 && bright>0,"GPU display differs from CPU display or Cornell frame is black");
    v.passed=true;
}

void request_export(Viewer &v,const ExportPlan& output) {
    if (v.saving || v.writing.valid()) {
        v.message="Save in progress"; v.title(v.window); return;
    }
    const bool suspended=!v.drawableIssue.empty();
    const bool retainFilm=suspended && v.film && v.film->submitted_spp();
    const bool retainSnapshot=suspended && !retainFilm && v.recovery.has_value();
    const bool active=v.film && v.generation==v.request && v.film->submitted_spp();
    if ((suspended || v.paused) && !active && !retainFilm && !retainSnapshot) {
        v.message="No samples to save.";
        v.log("save-no-samples",v.request); v.title(v.window); return;
    }
    const auto &settings=retainSnapshot ? v.recovery->settings : retainFilm ? v.filmSettings : v.settings;
    const auto generation=retainSnapshot ? v.recovery->snapshot->generation : retainFilm ? v.generation : v.request;
    const uint32_t boundary=retainSnapshot ? v.recovery->snapshot->spp :
        (retainFilm || active) ? v.film->submitted_spp() : 1u;
    v.saving=Export{output,settings,generation,boundary,v.exposure};
    v.message="Saving G"+std::to_string(generation)+" at "+std::to_string(boundary)+" spp";
    v.log("save-request",generation,0,boundary);
    v.title(v.window);
}

void advance_export(Viewer &v,bool drain=false) {
    using namespace std::chrono_literals;
    if (v.writing.valid() && (drain || v.writing.wait_for(0s)==std::future_status::ready)) {
        v.writing.get();
        v.message="Saved "+v.saving->output.paths()[0].filename().string();
        v.log("save-written",v.saving->generation,0,v.saving->spp);
        v.saving.reset();
        v.title(v.window);
    }
    if (!v.saving || v.writing.valid()) return;
    std::shared_ptr<const PathSnapshot> snapshot;
    if (v.recovery && v.recovery->snapshot->generation==v.saving->generation &&
        v.recovery->snapshot->spp==v.saving->spp)
        snapshot=v.recovery->snapshot;
    if (!snapshot && !v.reading.valid()) {
        if (v.work) return;
        auto &job=*v.saving;
        if (!v.film || v.generation!=job.generation || v.film->submitted_spp()!=job.spp) {
            if (v.request!=job.generation || !v.drawableIssue.empty() || v.paused || drain) {
                v.message=v.paused ? "No samples to save. Resume sampling first." :
                                     "Save canceled before requested sample boundary";
                v.log("save-canceled",job.generation,0,job.spp);
                v.saving.reset(); v.title(v.window);
            }
            return;
        }
        // Main-thread submit/reallocation stays suspended until the worker has copied an
        // immutable snapshot. Old Film ownership survives even when input replaces the request.
        PathFilm *film=v.film.get();
        v.reading=std::async(std::launch::async,[film] { @autoreleasepool { return film->snapshot(); } });
    }
    if (!snapshot) {
        if (!drain && v.reading.wait_for(0s)!=std::future_status::ready) return;
        snapshot=std::make_shared<PathSnapshot>(v.reading.get());
    }
    Export job=*v.saving;
    require(snapshot->generation==job.generation && snapshot->spp==job.spp,"saved Film identity mismatch");
    auto fields=film_metadata(v.context,job.settings,*snapshot,job.exposure);
    fields[@"request"]=@(job.generation);
    fields[@"sample_first"]=@0;
    fields[@"sample_end"]=@(job.spp);
    v.writing=std::async(std::launch::async,[snapshot=std::move(snapshot),job,fields]() {
        @autoreleasepool { save_snapshot(*snapshot,job.output,fields,job.exposure); }
    });
    v.log("save-copied",job.generation,0,job.spp);
    if (drain) advance_export(v,true);
}

void poll(Viewer &v, MTKView *view,bool drain=false) {
    if (!v.work) return;
    Work &work=*v.work;
    const auto status=work.command.status;
    if (status!=MTLCommandBufferStatusCompleted && status!=MTLCommandBufferStatusError) return;
    NSError *error=work.command.error;
    if (status==MTLCommandBufferStatusCompleted && v.lifecycle && v.lifecycle->simulate_completion_oom(work.generation)) {
        // The test substitutes the result of a real, retired command. Its GPU writes
        // are deliberately never published or read, as with an actual failed command.
        error=[NSError errorWithDomain:MTLCommandBufferErrorDomain code:MTLCommandBufferErrorOutOfMemory userInfo:nil];
    }
    if (status==MTLCommandBufferStatusError || error) {
        if ([error.domain isEqualToString:MTLCommandBufferErrorDomain] && error.code==MTLCommandBufferErrorOutOfMemory) {
            const CGSize failedSize=CGSizeMake(v.film->width(),v.film->height());
            if (work.trace) ++v.completions;
            v.log("completion-out-of-memory",work.generation,work.first,work.spp);
            v.work.reset();
            v.film.reset(); // A failed command may have partially written its generation.
            v.spp=0;
            v.allocation_failed(failedSize,std::runtime_error(v.recovery ? "GPU out of memory. Prior snapshot available." :
                                                                        "GPU out of memory. No recoverable samples."));
            return;
        }
        v.work.reset();
        throw std::runtime_error(error.localizedDescription.UTF8String ?: "Metal command error");
    }
    require(work.status.length>=16 && work.status.contents,"no completed diagnostics");
    const uint32_t *errors=static_cast<const uint32_t *>(work.status.contents);
    std::copy_n(errors,v.errors.size(),v.errors.begin());
    if (errors[0]||errors[1]||errors[2]||errors[3])
        throw std::runtime_error("Metal trace diagnostics index/stack/nonfinite/count = "+
            std::to_string(errors[0])+"/"+std::to_string(errors[1])+"/"+std::to_string(errors[2])+"/"+std::to_string(errors[3]));
    if (!drain && v.lifecycle && v.lifecycle->hold_receipts()) return;
    if (work.generation!=v.request || !same_size(*v.film,view.drawableSize) || drain) {
        if (work.trace) ++v.completions;
        if (work.generation==v.request) v.spp=work.spp; // Retire samples without presenting a stretched drawable.
        if (work.generation!=v.request || !same_size(*v.film,view.drawableSize)) {
            ++v.stale;
            v.log("reject-stale",work.generation,work.first,work.spp);
        } else v.log("drain",work.generation,work.first,work.spp);
        v.work.reset();
        return;
    }
    if (!work.presentedToLayer) {
        [work.drawable present];
        work.presentedToLayer=true;
        v.cover.hidden=YES;
    }
    if (work.pixels) {
        if (!work.presented->called.load()) return;
        // A zero-time callback can precede WindowServer compositing the latest drawable.
        if (work.presented->time.load()==0 && Clock::now()-work.sent<std::chrono::milliseconds(350)) return;
        verify_final(v,view,work);
    }
    v.spp=work.spp;
    if (work.spp) v.recovery.reset();
    v.published=work.generation;
    if (work.trace) ++v.completions;
    v.log(work.trace ? "complete" : "display-complete",work.generation,work.first,work.spp);
    v.work.reset();
    v.title(view.window);
    if (v.evidence && v.test==Viewer::Test::Start && v.spp>=8) {
        v.togglePause(view.window);
        v.test=Viewer::Test::Pausing;
        v.pausedSpp=v.spp;
        v.pausedSubmissions=v.submissions;
        v.pauseStart=Clock::now();
    }
}

void verify_pause(Viewer &v, NSWindow *window) {
    if (v.test!=Viewer::Test::Pausing) return;
    require(v.paused && !v.work && v.spp==v.pausedSpp && v.film->submitted_spp()==v.pausedSpp &&
            v.submissions==v.pausedSubmissions,"sample count/submission changed while paused");
    ++v.pauseTicks;
    if (Clock::now()-v.pauseStart<std::chrono::milliseconds(350)) return;
    auto snapshot=v.film->snapshot(true);
    require(!snapshot.raw_counts.empty() && snapshot.spp==v.pausedSpp && snapshot.generation==v.generation &&
        std::all_of(snapshot.raw_counts.begin(),snapshot.raw_counts.end(),[&](uint32_t n){return n==v.pausedSpp;}),
        "GPU Film did not retain the paused sample boundary");
    v.togglePause(window);
    v.test=Viewer::Test::Resumed;
}
LifecycleState lifecycle_state(const Viewer &v) {
    LifecycleState s;
    s.request=v.request; s.film_generation=v.film ? v.generation : 0; s.published_generation=v.published;
    bool trace=v.work && v.work->trace;
    s.inflight_generation=trace ? v.work->generation : 0;
    s.inflight_spp=trace ? v.work->spp : 0;
    s.inflight_gpu_completed=trace && v.work->command.status==MTLCommandBufferStatusCompleted;
    s.submissions=v.submissions; s.completions=v.completions; s.stale_drops=v.stale;
    s.film_allocations=v.allocations; s.live_films=uint64_t(bool(v.film)); s.max_live_films=v.maxLive;
    s.inflight=uint64_t(trace); s.max_inflight=v.maxFlight; s.spp=v.spp;
    s.film_bytes=v.film ? v.film->storage_bytes() : 0; s.max_film_bytes=v.maxBytes;
    s.width=v.film ? v.film->width() : 0; s.height=v.film ? v.film->height() : 0;
    s.drawable_suspended=!v.drawableIssue.empty();
    s.settings=v.settings; s.exposure=v.exposure; s.paused=v.paused;
    return s;
}

void export_action(const std::shared_ptr<Viewer> &v) {
    if (v->lifecycle) {
        request_export(*v,ExportPlan(v->lifecycleDir/v->lifecycle->save_name()));
        return;
    }
    std::weak_ptr<Viewer> weak=v;
    choose_export(v->window,[weak](const ExportPlan& output) {
        if (auto owner=weak.lock(); owner && !owner->closing) request_export(*owner,output);
    });
}

InteractionActions make_actions(const std::shared_ptr<Viewer> &v) {
    InteractionActions a;
    std::weak_ptr<Viewer> weak=v;
    a.scene=[weak](const std::string &name) {
        auto v=weak.lock();
        if (!v || name==v->settings.scene) return;
        v->settings.scene=name; v->settings.yaw=v->settings.pitch=0; v->settings.zoom=1;
        v->invalidate("scene");
    };
    a.estimator=[weak](Integrator value) {
        if (auto v=weak.lock(); v && value!=v->settings.integrator) {
            v->settings.integrator=value; v->invalidate("estimator");
        }
    };
    a.accel=[weak](Accel value) {
        if (auto v=weak.lock(); v && value!=v->settings.accel) {
            v->settings.accel=value; v->invalidate("acceleration");
        }
    };
    a.roughness=[weak](double value) {
        if (auto v=weak.lock(); v && value!=v->settings.galleryRoughness) {
            v->settings.galleryRoughness=value; v->invalidate("roughness");
        }
    };
    a.exposure=[weak](double ev) {
        auto v=weak.lock();
        if (!v || ev==v->exposure) return;
        v->exposure=ev; v->displayDirty=true; v->log("exposure",v->request,v->spp,v->spp); v->title(v->window);
    };
    a.pause=[weak] { if (auto v=weak.lock()) v->togglePause(v->window); };
    a.reset=[weak] { if (auto v=weak.lock()) v->invalidate("reset"); };
    a.save=[weak] { if (auto v=weak.lock()) export_action(v); };
    return a;
}

void service_export(Viewer &v,bool drain=false) {
    try { advance_export(v,drain); }
    catch (const std::exception &error) {
        v.saving.reset(); v.message=std::string("Save failed: ")+error.what(); v.title(v.window);
        if (v.lifecycle) throw;
    }
}
} // namespace

@interface PTFilmView : MTKView {
@public
    std::shared_ptr<Viewer> owner;
    NSPoint lastDrag;
    BOOL dragging;
}
@end
@implementation PTFilmView
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (void)keyDown:(NSEvent *)event {
    NSString *key=event.charactersIgnoringModifiers.lowercaseString;
    if (event.isARepeat) return;
    if ([key isEqualToString:@" "]) owner->togglePause(self.window);
    else if ([key isEqualToString:@"r"]) owner->invalidate("reset");
    else if ([key isEqualToString:@"s"]) export_action(owner);
    else [super keyDown:event];
}
- (void)mouseDown:(NSEvent *)event {
    [self.window makeFirstResponder:self];
    dragging=YES; lastDrag=event.locationInWindow;
}
- (void)mouseDragged:(NSEvent *)event {
    if (!dragging) return;
    NSPoint p=event.locationInWindow;
    owner->orbit(p.x-lastDrag.x,lastDrag.y-p.y); lastDrag=p;
}
- (void)mouseUp:(NSEvent *)event { dragging=NO; }
- (void)scrollWheel:(NSEvent *)event {
    owner->zoom(event.scrollingDeltaY/(event.hasPreciseScrollingDeltas ? 12.0 : 1.0));
}
@end

// Hide obsolete content during an input burst without intercepting subsequent user input.
@interface PTFilmCover : NSView
@end
@implementation PTFilmCover
- (NSView *)hitTest:(NSPoint)point { return nil; }
@end

@interface PTFilmWindowDelegate : NSObject<MTKViewDelegate,NSWindowDelegate> {
@public
    std::shared_ptr<Viewer> owner;
}
@end
@implementation PTFilmWindowDelegate
- (void)mtkView:(MTKView *)view drawableSizeWillChange:(CGSize)size { owner->size(size); }
- (void)drawInMTKView:(MTKView *)view {
    try { submit(*owner,view); } catch (const std::exception &error) { owner->failure=error.what(); }
}
- (void)windowWillClose:(NSNotification *)note { owner->closing=true; }
- (void)windowDidDeminiaturize:(NSNotification *)note { owner->displayDirty=true; }
@end

int run_progressive_viewer(const std::string& shader,const std::filesystem::path& test_dir,
                           const std::filesystem::path& lifecycle_dir,bool diagnostics) {
    auto v=std::make_shared<Viewer>();
    // AppKit may extend view ownership beyond this function's stack. Close the
    // evidence file on every return/throw, independent of the controller's ARC lifetime.
    struct CloseEventLog {
        std::ofstream& stream;
        ~CloseEventLog() { if (stream.is_open()) stream.close(); }
    } closeEventLog{v->eventLog};
    v->context=pt::metal::open_context(shader);
    v->display=display_pipeline(v->context);
    require(test_dir.empty() || lifecycle_dir.empty(),"select a single viewer self-test");
    v->settings.integrator=test_dir.empty() ? pt::Integrator::Mis : pt::Integrator::Bsdf;
    v->settings.width=v->settings.height=0;
    v->diagnostics=diagnostics || !lifecycle_dir.empty();
    if (!lifecycle_dir.empty()) {
        std::filesystem::create_directories(lifecycle_dir);
        v->lifecycleDir=lifecycle_dir;
        v->lifecycle=std::make_unique<pt::metal::LifecycleChecks>(lifecycle_dir);
        v->eventLog.open(lifecycle_dir/"metal-events.jsonl");
        require(v->eventLog.good(),"cannot create lifecycle diagnostic log");
    }
    v->settings.spp=test_dir.empty()?4096:96;
    if (!test_dir.empty()) {
        std::filesystem::create_directories(test_dir);
        v->evidence=[NSURL fileURLWithFileSystemRepresentation:test_dir.c_str() isDirectory:YES relativeToURL:nil];
        v->exposure=0.5;
    }
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    __attribute__((objc_precise_lifetime)) PTFilmWindowDelegate *delegate=[PTFilmWindowDelegate new];
    delegate->owner=v;
    NSRect rect=v->evidence ? NSMakeRect(0,0,265,145) :
        (v->lifecycle ? NSMakeRect(0,0,360,240) : NSMakeRect(0,0,620,380));
    NSWindow *window=[[NSWindow alloc] initWithContentRect:rect styleMask:NSWindowStyleMaskTitled|
        NSWindowStyleMaskClosable|NSWindowStyleMaskMiniaturizable|NSWindowStyleMaskResizable
        backing:NSBackingStoreBuffered defer:NO];
    v->window=window;
    window.releasedWhenClosed=NO;
    window.delegate=delegate;
    window.title=[NSString stringWithFormat:@"PathTraceLab · Metal · %@ · Cornell",v->context.device.name];
    PTFilmView *view=[[PTFilmView alloc] initWithFrame:rect device:v->context.device];
    view->owner=v;
    view.colorPixelFormat=MTLPixelFormatBGRA8Unorm;
    view.colorspace=NSColorSpace.sRGBColorSpace.CGColorSpace;
    view.presentsWithTransaction=NO;
    view.framebufferOnly=v->evidence==nil;
    view.paused=YES;
    view.enableSetNeedsDisplay=NO;
    view.delegate=delegate;
    NSView *container=[[NSView alloc] initWithFrame:rect];
    window.contentView=container;
    view.autoresizingMask=NSViewWidthSizable|NSViewHeightSizable;
    [container addSubview:view];
    PTFilmCover *cover=[[PTFilmCover alloc] initWithFrame:rect];
    cover.wantsLayer=YES;
    cover.layer.backgroundColor=NSColor.blackColor.CGColor;
    cover.autoresizingMask=NSViewWidthSizable|NSViewHeightSizable;
    [container addSubview:cover];
    v->cover=cover;
    [window makeFirstResponder:view];
    NSMenu *menu=[NSMenu new];
    NSMenuItem *appItem=[NSMenuItem new];
    [menu addItem:appItem];
    appItem.submenu=[NSMenu new];
    NSMenuItem *quit=[appItem.submenu addItemWithTitle:@"Quit PathTraceLab" action:@selector(performClose:) keyEquivalent:@"q"];
    quit.target=window;
    NSApp.mainMenu=menu;
    if (v->evidence) window.level=CGWindowLevelForKey(kCGDockWindowLevelKey)+1; // Bounded calibration surface, below the main menu.
    [window center];
    if (!v->evidence) v->controls=pt::metal::make_controls(window,v->settings,v->exposure,make_actions(v));
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSApp activate];
        [window makeKeyAndOrderFront:nil];
        [window orderFrontRegardless];
    });

    const auto deadline=Clock::now()+std::chrono::seconds(120);
    NSTimer *ticker=[NSTimer timerWithTimeInterval:1.0/30.0 repeats:YES block:^(NSTimer *timer) {
        try {
            poll(*v,view);
            service_export(*v);
            verify_pause(*v,window);
            bool visible=window.visible && !window.miniaturized &&
                (!v->submissions || (window.occlusionState & NSWindowOcclusionStateVisible));
            bool needsSamples=!v->paused && v->spp<uint32_t(v->settings.spp);
            if (visible && v->size(view.drawableSize) && (needsSamples || v->displayDirty) && !v->work && !v->reading.valid() &&
                !v->closing && !v->passed && v->failure.empty()) [view draw];
            if (v->lifecycle && !v->closing)
                v->lifecycle->tick(window,view,v->controls,lifecycle_state(*v));
        } catch (const std::exception &error) { v->failure=error.what(); }
        if ((v->evidence || v->lifecycle) && Clock::now()>deadline && !v->passed && v->failure.empty())
            v->failure="progressive self-test timed out at "+std::to_string(v->spp)+" spp";
        if (v->passed || v->closing || !v->failure.empty()) {
            [timer invalidate];
            [NSApp stop:nil];
            [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined location:NSZeroPoint
                modifierFlags:0 timestamp:0 windowNumber:0 context:nil subtype:0 data1:0 data2:0] atStart:NO];
        }
    }];
    [NSRunLoop.mainRunLoop addTimer:ticker forMode:NSRunLoopCommonModes];
    [NSApp run];
    [ticker invalidate];
    view.delegate=nil;
    v->closing=true;
    if (v->controls) {
        pt::metal::close_controls(v->controls);
        v->controls=nil;
    }
    if (v->work) {
        [v->work->command waitUntilCompleted];
        poll(*v,view,true);
    }
    service_export(*v,true);
    v->film.reset();
    v->recovery.reset();
    v->log(v->failure.empty() ? "closed" : "failed",v->request);
    window.delegate=nil;
    [window close];
    view->owner.reset();
    delegate->owner.reset();
    if (v->lifecycle && v->failure.empty()) {
        try { v->lifecycle->finish(lifecycle_state(*v)); }
        catch (...) { v->log("lifecycle-failed",v->request); throw; }
    }
    if (!v->failure.empty()) throw std::runtime_error(v->failure);
    if (v->evidence && !v->passed) throw std::runtime_error("window closed before progressive verification");
    if (v->passed) std::cout<<"Progressive Cornell verified in "<<test_dir<<'\n';
    return 0;
}
