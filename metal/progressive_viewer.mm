#include "progressive_viewer.hpp"
#include "path_film.hpp"
#include "pt_version.hpp"
#include "window_receipt.hpp"

#import <AppKit/AppKit.h>
#import <MetalKit/MetalKit.h>
#import <QuartzCore/CAMetalLayer.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <iostream>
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
    uint32_t spp;
    id<MTLCommandBuffer> command;
    id<MTLBuffer> status, pixels;
    NSUInteger stride = 0;
    std::shared_ptr<Receipt> presented = std::make_shared<Receipt>();
    Clock::time_point sent;
};

struct Viewer {
    Context context;
    Scene scene = makeScene("cornell");
    RenderSettings settings;
    id<MTLRenderPipelineState> display;
    NSURL *evidence = nil;
    std::unique_ptr<PathFilm> film;
    std::unique_ptr<Work> work;
    uint64_t generation = 0;
    uint32_t spp = 0, submissions = 0;
    std::array<uint32_t,4> errors{};
    bool paused = false, closing = false, passed = false;
    double exposure = 0;
    std::string failure;
    enum class Test { Start, Pausing, Resumed } test = Test::Start;
    uint32_t pausedSpp = 0, pausedSubmissions = 0, pauseTicks = 0;
    Clock::time_point pauseStart;

    void title(NSWindow *window) const {
        if (!film) return;
        window.title = [NSString stringWithFormat:@"Metal · %@ · Cornell · G%llu · %u spp · %d×%d · nonfinite %u%@",
                        context.device.name, (unsigned long long)generation, spp, film->width(), film->height(), errors[2],
                        paused ? @" · Paused" : @""];
    }

    void togglePause(NSWindow *window) {
        paused = !paused;
        title(window);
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
    if (v.work || v.paused || v.closing || !view.window.visible || view.window.miniaturized ||
        view.drawableSize.width <= 0 || view.drawableSize.height <= 0) return;
    MTLRenderPassDescriptor *pass = view.currentRenderPassDescriptor;
    id<CAMetalDrawable> drawable = view.currentDrawable;
    if (!pass || !drawable) return;
    const NSUInteger w = drawable.texture.width, h = drawable.texture.height;
    if (!w || !h) return;
    require(w<=16384 && h<=16384 && w*h<=16777216,"drawable exceeds supported Film dimensions");
    if (!v.film || v.film->width()!=int(w) || v.film->height()!=int(h)) {
        // All prior commands have completed. Resize events never allocate intermediate generations.
        v.film.reset();
        v.spp = 0;
        v.settings.width = int(w);
        v.settings.height = int(h);
        v.film = std::make_unique<PathFilm>(v.context,v.scene,v.settings,++v.generation);
    }
    const uint32_t first = v.film->submitted_spp(), target = uint32_t(v.settings.spp);
    if (first >= target) return;
    const uint32_t batch = std::min(v.evidence ? 4u : 1u,target-first);
    auto work = std::make_unique<Work>();
    work->generation = v.generation;
    work->spp = first+batch;
    work->command = [v.context.queue commandBuffer];
    require(work->command != nil,"create trace/display command");
    work->command.label = @"progressive trace → display → status";
    v.film->encode_trace(work->command,first,batch);
    auto render = [work->command renderCommandEncoderWithDescriptor:pass];
    require(render != nil,"create Film display encoder");
    [render setRenderPipelineState:v.display];
    v.film->encode_display(render,v.exposure);
    [render drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [render endEncoding];
    work->status = v.film->encode_error_status(work->command);
    if (v.evidence && work->spp == target) capture_drawable(v,*work,drawable);
    [work->command presentDrawable:drawable];
    work->sent = Clock::now();
    [work->command commit];
    ++v.submissions;
    v.work = std::move(work);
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
    NSDictionary *composited = presented>0 ? @{} :
        verify_composited_window(view,v.evidence,work.pixels,work.stride,w,h);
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

void poll(Viewer &v, MTKView *view) {
    if (!v.work) return;
    Work &work=*v.work;
    if (work.command.status==MTLCommandBufferStatusError)
        throw std::runtime_error(work.command.error.localizedDescription.UTF8String ?: "Metal command error");
    if (work.command.status!=MTLCommandBufferStatusCompleted) return;
    require(work.status.length>=16 && work.status.contents,"no completed diagnostics");
    const uint32_t *errors=static_cast<const uint32_t *>(work.status.contents);
    std::copy_n(errors,v.errors.size(),v.errors.begin());
    if (errors[0]||errors[1]||errors[2]||errors[3])
        throw std::runtime_error("Metal trace diagnostics index/stack/nonfinite/count = "+
            std::to_string(errors[0])+"/"+std::to_string(errors[1])+"/"+std::to_string(errors[2])+"/"+std::to_string(errors[3]));
    if (!same_size(*v.film,view.drawableSize) || work.generation!=v.generation) {
        v.work.reset();
        return;
    }
    if (work.pixels) {
        if (!work.presented->called.load()) return;
        // A zero-time callback can precede WindowServer compositing the latest drawable.
        if (work.presented->time.load()==0 && Clock::now()-work.sent<std::chrono::milliseconds(350)) return;
        verify_final(v,view,work);
    }
    v.spp=work.spp;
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
} // namespace

@interface PTFilmView : MTKView {
@public
    std::shared_ptr<Viewer> owner;
}
@end
@implementation PTFilmView
- (BOOL)acceptsFirstResponder { return YES; }
- (void)keyDown:(NSEvent *)event {
    if ([event.charactersIgnoringModifiers isEqualToString:@" "] && !event.isARepeat) owner->togglePause(self.window);
    else [super keyDown:event];
}
@end

@interface PTFilmWindowDelegate : NSObject<MTKViewDelegate,NSWindowDelegate> {
@public
    std::shared_ptr<Viewer> owner;
}
@end
@implementation PTFilmWindowDelegate
- (void)mtkView:(MTKView *)view drawableSizeWillChange:(CGSize)size {}
- (void)drawInMTKView:(MTKView *)view {
    try { submit(*owner,view); } catch (const std::exception &error) { owner->failure=error.what(); }
}
- (void)windowWillClose:(NSNotification *)note { owner->closing=true; }
@end

int run_progressive_viewer(const std::string& shader,const std::filesystem::path& test_dir) {
    auto v=std::make_shared<Viewer>();
    v->context=pt::metal::open_context(shader);
    v->display=display_pipeline(v->context);
    v->settings.integrator=pt::Integrator::Bsdf;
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
    NSRect rect=v->evidence?NSMakeRect(0,0,265,145):NSMakeRect(0,0,620,380);
    NSWindow *window=[[NSWindow alloc] initWithContentRect:rect styleMask:NSWindowStyleMaskTitled|
        NSWindowStyleMaskClosable|NSWindowStyleMaskMiniaturizable|NSWindowStyleMaskResizable
        backing:NSBackingStoreBuffered defer:NO];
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
    window.contentView=view;
    [window makeFirstResponder:view];
    NSMenu *menu=[NSMenu new];
    NSMenuItem *appItem=[NSMenuItem new];
    [menu addItem:appItem];
    appItem.submenu=[NSMenu new];
    NSMenuItem *quit=[appItem.submenu addItemWithTitle:@"Quit PathTraceLab" action:@selector(performClose:) keyEquivalent:@"q"];
    quit.target=window;
    NSApp.mainMenu=menu;
    [window center];
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSApp activate];
        [window makeKeyAndOrderFront:nil];
        [window orderFrontRegardless];
    });

    const auto deadline=Clock::now()+std::chrono::seconds(120);
    NSTimer *ticker=[NSTimer timerWithTimeInterval:1.0/30.0 repeats:YES block:^(NSTimer *timer) {
        try {
            poll(*v,view);
            verify_pause(*v,window);
            bool visible=window.visible && !window.miniaturized &&
                (!v->submissions || (window.occlusionState & NSWindowOcclusionStateVisible));
            bool needsSamples=!v->film || !same_size(*v->film,view.drawableSize) || v->spp<uint32_t(v->settings.spp);
            if (visible && needsSamples && !v->paused && !v->work && !v->closing && !v->passed && v->failure.empty())
                [view draw];
        } catch (const std::exception &error) { v->failure=error.what(); }
        if (v->evidence && Clock::now()>deadline && !v->passed && v->failure.empty())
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
    if (v->work) [v->work->command waitUntilCompleted];
    window.delegate=nil;
    [window close];
    if (!v->failure.empty()) throw std::runtime_error(v->failure);
    if (v->evidence && !v->passed) throw std::runtime_error("window closed before progressive verification");
    if (v->passed) std::cout<<"Progressive Cornell verified in "<<test_dir<<'\n';
    return 0;
}
