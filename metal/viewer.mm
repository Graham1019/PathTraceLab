#import <AppKit/AppKit.h>
#import <MetalKit/MetalKit.h>
#import <QuartzCore/CAMetalLayer.h>

#include "probe.hpp"
#include "first_hit.hpp"
#include "progressive_viewer.hpp"
#include "window_receipt.hpp"
#include "pt_version.hpp"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <filesystem>
#include <iostream>
#include <memory>
#include <stdexcept>
#include <string>

namespace {
using Clock = std::chrono::steady_clock;

std::runtime_error errorFrom(NSString *operation, NSError *error) {
    NSString *message = [NSString stringWithFormat:@"%@: %@", operation,
                         error.localizedDescription ?: @"unknown error"];
    return std::runtime_error(message.UTF8String);
}

struct Presentation {
    std::atomic<double> time{0};
    std::atomic<bool> called{false};
};

struct Frame {
    uint32_t width = 0, height = 0;
    NSUInteger stride = 0;
    id<MTLCommandBuffer> commands = nil;
    id<MTLBuffer> readback = nil;
    std::shared_ptr<Presentation> presentation = std::make_shared<Presentation>();
    Clock::time_point submitted = Clock::now();
};

struct State {
    pt::metal::Context context;
    std::unique_ptr<pt::metal::FirstHitView> first_hit;
    id<MTLRenderPipelineState> display = nil;
    id<MTLBuffer> film = nil;
    NSURL *evidence = nil;
    bool development = false;
    bool closing = false;
    bool redraw = true;
    bool passed = false;
    NSDictionary *composited_receipt = nil;
    unsigned submissions = 0, drawAttempts = 0, drawCallbacks = 0, missingDrawables = 0;
    unsigned retries = 0, zeroTimeCallbacks = 0;
    NSInteger lastCommandStatus = -1;
    NSUInteger lastDrawableID = 0;
    std::string error;
    std::unique_ptr<Frame> frame;
};

id<MTLRenderPipelineState> makeDisplayPipeline(const pt::metal::Context &context) {
    MTLRenderPipelineDescriptor *descriptor = [MTLRenderPipelineDescriptor new];
    descriptor.label = @"MT0 checkerboard display";
    descriptor.vertexFunction = [context.library newFunctionWithName:@"pt_fullscreen"];
    descriptor.fragmentFunction = [context.library newFunctionWithName:@"pt_present"];
    descriptor.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    if (!descriptor.vertexFunction || !descriptor.fragmentFunction)
        throw std::runtime_error("metallib is missing the MT0 display entry points");
    NSError *error = nil;
    id<MTLRenderPipelineState> pipeline =
        [context.device newRenderPipelineStateWithDescriptor:descriptor error:&error];
    if (!pipeline) throw errorFrom(@"create display pipeline", error);
    return pipeline;
}

void submit(State &state, MTKView *view) {
    if (state.closing || state.frame || !state.redraw || !view.window.visible ||
        view.window.miniaturized || view.drawableSize.width <= 0 || view.drawableSize.height <= 0)
        return;

    MTLRenderPassDescriptor *pass = view.currentRenderPassDescriptor;
    id<CAMetalDrawable> drawable = view.currentDrawable;
    if (!pass || !drawable) {
        ++state.missingDrawables;
        return;
    }
    state.lastDrawableID = drawable.drawableID;

    const NSUInteger width = drawable.texture.width, height = drawable.texture.height;
    const NSUInteger maxBuffer = state.context.device.maxBufferLength;
    if (!width || !height) return;
    if (width > UINT32_MAX || height > UINT32_MAX || width > maxBuffer / 16 / height)
        throw std::runtime_error("drawable exceeds Metal Film buffer limits");

    auto frame = std::make_unique<Frame>();
    frame->width = static_cast<uint32_t>(width);
    frame->height = static_cast<uint32_t>(height);
    const NSUInteger size = width * height * 16;
    if (state.film.length != size)
        state.film = [state.context.device newBufferWithLength:size options:MTLResourceStorageModePrivate];
    if (!state.film) throw std::runtime_error("allocate private float4 Film");
    state.film.label = @"MT0 compute Film";
    id<MTLCommandBuffer> commands = [state.context.queue commandBuffer];
    if (!commands) throw std::runtime_error("allocate viewer command buffer");
    commands.label = @"MT0 compute, display and optional evidence copy";

    if (state.first_hit)
        state.first_hit->encode(commands, state.film, frame->width, frame->height);
    else
        pt::metal::encode_pattern(state.context, commands, state.film, frame->width, frame->height);
    id<MTLRenderCommandEncoder> render = [commands renderCommandEncoderWithDescriptor:pass];
    if (!render) throw std::runtime_error("allocate drawable render encoder");
    const uint32_t dimensions[] = {frame->width, frame->height};
    [render setRenderPipelineState:state.display];
    [render setFragmentBuffer:state.film offset:0 atIndex:0];
    [render setFragmentBytes:dimensions length:sizeof(dimensions) atIndex:1];
    [render drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [render endEncoding];

    if (state.evidence) {
        frame->stride = (width * 4 + 255) & ~NSUInteger(255);
        if (frame->stride > maxBuffer / height) throw std::runtime_error("readback exceeds device limits");
        frame->readback = [state.context.device newBufferWithLength:frame->stride * height
                                                             options:MTLResourceStorageModeShared];
        if (!frame->readback) throw std::runtime_error("allocate evidence readback");
        id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
        if (!blit) throw std::runtime_error("allocate evidence blit encoder");
        [blit copyFromTexture:drawable.texture sourceSlice:0 sourceLevel:0
                 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(width, height, 1)
                     toBuffer:frame->readback destinationOffset:0 destinationBytesPerRow:frame->stride
         destinationBytesPerImage:frame->stride * height];
        [blit endEncoding];
        // The callback owns only this receipt. It can outlive the view or its delegate.
        auto receipt = frame->presentation;
        [drawable addPresentedHandler:^(id<MTLDrawable> shown) {
            receipt->time.store(shown.presentedTime);
            receipt->called.store(true);
        }];
    }
    [commands presentDrawable:drawable];
    frame->commands = commands;
    [commands commit];
    state.frame = std::move(frame);
    ++state.submissions;
    state.redraw = false;
}

void writeData(NSData *data, NSURL *directory, NSString *filename) {
    if (!data) throw std::runtime_error("failed to encode window evidence");
    NSError *error = nil;
    if (![data writeToURL:[directory URLByAppendingPathComponent:filename]
                  options:NSDataWritingAtomic error:&error])
        throw errorFrom(filename, error);
}

void recordFrame(const State &state, MTKView *view) {
    const Frame &frame = *state.frame;
    const auto width = frame.width, height = frame.height;
    NSBitmapImageRep *image =
        [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:nullptr pixelsWide:width pixelsHigh:height
                                             bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO
                                            colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:width * 4
                                              bitsPerPixel:32];
    if (!image.bitmapData || !frame.readback.contents) throw std::runtime_error("unavailable bitmap data");
    auto *bytes = static_cast<const uint8_t *>(frame.readback.contents);
    auto *rgba = image.bitmapData;
    unsigned maximumError = 0;
    uint64_t mismatches = 0, checked = 0;
    NSMutableArray *samples = [NSMutableArray array];
    for (uint32_t y = 0; y < height; ++y) {
        for (uint32_t x = 0; x < width; ++x) {
            const uint8_t *bgra = bytes + y * frame.stride + x * 4;
            const int actual[] = {bgra[2], bgra[1], bgra[0], bgra[3]};
            const bool anchor = (x == 0 && y == 0) || (x == width/2 && y == height/2) ||
                                (x + 1 == width && y + 1 == height);
            const bool test = !state.first_hit || anchor || (x % 37 == 12 && y % 31 == 8);
            const std::array<int,4> expected = state.first_hit && test
                ? state.first_hit->reference(x, y, width, height) : std::array<int,4>{
                static_cast<int>(std::lround(255.0 * x / std::max(1u, width - 1))),
                static_cast<int>(std::lround(255.0 * y / std::max(1u, height - 1))),
                ((x / 32 + y / 32) % 2) ? 191 : 64, 255};
            unsigned pixelError = 0;
            for (unsigned channel = 0; channel < 4; ++channel) {
                rgba[(size_t(y) * width + x) * 4 + channel] = static_cast<uint8_t>(actual[channel]);
                if (test) pixelError = std::max(pixelError, static_cast<unsigned>(std::abs(actual[channel] - expected[channel])));
            }
            checked += test;
            maximumError = std::max(maximumError, pixelError);
            mismatches += pixelError > 1;
            if (anchor) {
                [samples addObject:@{@"xy": @[@(x), @(y)],
                                     @"expected_rgba8": @[@(expected[0]), @(expected[1]), @(expected[2]), @(expected[3])],
                                     @"actual_rgba8": @[@(actual[0]), @(actual[1]), @(actual[2]), @(actual[3])]}];
            }
        }
    }
    NSString *stem = state.first_hit ? @"mt1-first-hit" : @"mt0-metal-window";
    writeData([image representationUsingType:NSBitmapImageFileTypePNG properties:@{}], state.evidence,
              [stem stringByAppendingPathExtension:@"png"]);
    NSDictionary *report = @{
        @"source_sha": @PT_SHA, @"configuration": @PT_CONFIG, @"backend": @"metal",
        @"device": state.context.device.name, @"registry_id": @(state.context.device.registryID),
        @"library_path": [NSString stringWithUTF8String:state.context.library_path.c_str()],
        @"shader_mode": state.development ? @"development-source" : @"precompiled-metallib",
        @"os": NSProcessInfo.processInfo.operatingSystemVersionString,
        @"window_points": @[@(view.bounds.size.width), @(view.bounds.size.height)],
        @"drawable_pixels": @[@(width), @(height)], @"presented_time_s": @(frame.presentation->time.load()),
        @"presents_with_transaction": @(view.presentsWithTransaction),
        @"composited_window": state.composited_receipt ?: @{},
        @"capture": @"rendered drawable BGRA8Unorm, blit before present; content only",
        @"view": state.first_hit ? @(state.first_hit->mode_name.c_str()) : @"pattern",
        @"scene": state.first_hit ? @(state.first_hit->scene_name.c_str()) : @"pattern",
        @"png": [stem stringByAppendingPathExtension:@"png"], @"submissions": @(state.submissions),
        @"pixels_checked": @(checked), @"tolerance_unorm_codes": @1,
        @"max_channel_error": @(maximumError), @"mismatched_pixels": @(mismatches),
        @"samples": samples, @"passed": @(mismatches == 0)};
    NSError *error = nil;
    NSData *json = [NSJSONSerialization dataWithJSONObject:report options:NSJSONWritingPrettyPrinted error:&error];
    if (!json) throw errorFrom(@"encode JSON", error);
    writeData(json, state.evidence, [stem stringByAppendingPathExtension:@"json"]);
    if (mismatches)
        throw std::runtime_error("presented drawable differs from CPU reference; see window evidence");
}

void poll(State &state, MTKView *view) {
    if (!state.frame) return;
    const auto &frame = *state.frame;
    const auto status = frame.commands.status;
    state.lastCommandStatus = status;
    if (status == MTLCommandBufferStatusError) throw errorFrom(@"Metal display command", frame.commands.error);
    if (status != MTLCommandBufferStatusCompleted) return;
    if (state.first_hit) state.first_hit->check_status();
    if (state.evidence) {
        if (frame.presentation->called.load() && frame.presentation->time.load() == 0 &&
            state.zeroTimeCallbacks >= 1 && !state.composited_receipt) {
            state.composited_receipt = verify_composited_window(view, state.evidence, frame.readback,
                                                               frame.stride, frame.width, frame.height);
        }
        if (frame.presentation->time.load() > 0 || state.composited_receipt) {
            recordFrame(state, view);
            state.passed = true;
        } else if (Clock::now() - frame.submitted < std::chrono::seconds(2)) {
            return;
        } else {
            ++state.retries;
            if (frame.presentation->called.load()) ++state.zeroTimeCallbacks;
            // A drawable acquired while the window was becoming visible can be dropped.
            state.redraw = true;
        }
    }
    state.frame.reset();
}
} // namespace

@interface PTProbeWindowDelegate : NSObject<MTKViewDelegate, NSWindowDelegate> {
@public
    std::shared_ptr<State> state;
}
@end

@implementation PTProbeWindowDelegate
- (void)mtkView:(MTKView *)view drawableSizeWillChange:(CGSize)size {
    state->redraw = true;
}
- (void)drawInMTKView:(MTKView *)view {
    try {
        ++state->drawCallbacks;
        submit(*state, view);
    } catch (const std::exception &error) {
        state->error = error.what();
    }
}
- (void)windowWillClose:(NSNotification *)notification {
    state->closing = true;
}
- (void)windowDidDeminiaturize:(NSNotification *)notification {
    state->redraw = true;
}
@end

namespace {
int runWindow(const std::string &shader, const std::filesystem::path &output,
              const std::string &scene, const std::string &mode) {
    auto state = std::make_shared<State>();
    state->context = pt::metal::open_context(shader);
    state->display = makeDisplayPipeline(state->context);
    if (!mode.empty()) state->first_hit = std::make_unique<pt::metal::FirstHitView>(state->context, scene, mode);
    state->development = !shader.empty();
    if (!output.empty()) {
        std::filesystem::create_directories(output);
        state->evidence = [NSURL fileURLWithFileSystemRepresentation:output.c_str()
                                                        isDirectory:YES relativeToURL:nil];
    }
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];


    // AppKit and MetalKit both hold weak delegate references.
    __attribute__((objc_precise_lifetime)) PTProbeWindowDelegate *delegate = [PTProbeWindowDelegate new];
    delegate->state = state;
    const NSRect bounds = NSMakeRect(0, 0, 481, 321);
    NSWindow *window = [[NSWindow alloc] initWithContentRect:bounds
                                                 styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                                           NSWindowStyleMaskResizable | NSWindowStyleMaskMiniaturizable
                                                   backing:NSBackingStoreBuffered defer:NO];
    window.releasedWhenClosed = NO;
    window.title = [NSString stringWithFormat:@"PathTraceLab · Metal · %@ · %@",
                    state->first_hit ? @(mode.c_str()) : @"MT0", state->context.device.name];
    window.delegate = delegate;
    MTKView *view = [[MTKView alloc] initWithFrame:bounds device:state->context.device];
    view.colorPixelFormat = MTLPixelFormatBGRA8Unorm;
    // This queue presents its drawable through MTLCommandBuffer, outside a CA transaction.
    view.presentsWithTransaction = NO;
    view.colorspace = NSColorSpace.sRGBColorSpace.CGColorSpace;
    view.framebufferOnly = state->evidence == nil;
    view.paused = YES;
    view.enableSetNeedsDisplay = NO;
    view.delegate = delegate;
    window.contentView = view;
    NSMenu *menu = [NSMenu new];
    NSMenuItem *appItem = [NSMenuItem new];
    [menu addItem:appItem];
    appItem.submenu = [NSMenu new];
    NSMenuItem *quit = [appItem.submenu addItemWithTitle:@"Quit PathTraceLab" action:@selector(performClose:)
                                         keyEquivalent:@"q"];
    quit.target = window;
    NSApp.mainMenu = menu;
    if (state->evidence) window.level=CGWindowLevelForKey(kCGDockWindowLevelKey)+1; // Bounded calibration surface, below the main menu.
    [window center];
    // AppKit commits its layer tree and updates window visibility on its main event loop.
    // Ordering after the loop starts also works when launching a bare executable from a shell.
    dispatch_async(dispatch_get_main_queue(), ^{
        if (@available(macOS 14.0, *)) [NSApp activate];
        else [NSApp activateIgnoringOtherApps:YES];
        [window makeKeyAndOrderFront:nil];
        [window orderFrontRegardless];
    });

    const auto deadline = Clock::now() + std::chrono::seconds(20);
    NSTimer *ticker = [NSTimer timerWithTimeInterval:0.05 repeats:YES block:^(NSTimer *timer) {
        try {
            poll(*state, view);
            // Window visibility may lag the first layer transaction. Rendering a bounded first
            // frame allows that transaction to start even before an occlusion notification.
            if (state->redraw && !state->frame && !state->closing && !window.miniaturized &&
                window.visible && (state->submissions == 0 || state->evidence ||
                                   (window.occlusionState & NSWindowOcclusionStateVisible))) {
                ++state->drawAttempts;
                [view draw];
            }
        } catch (const std::exception &error) {
            state->error = error.what();
        }
        if (state->evidence && Clock::now() > deadline && !state->passed && state->error.empty())
            state->error = "timed out waiting for a visible completed Metal drawable";
        if (state->closing || state->passed || !state->error.empty()) {
            [timer invalidate];
            [NSApp stop:nil];
            // stop: takes effect at the end of an AppKit event, including when called by a timer.
            [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined
                        location:NSZeroPoint modifierFlags:0 timestamp:0 windowNumber:0
                        context:nil subtype:0 data1:0 data2:0] atStart:NO];
        }
    }];
    [NSRunLoop.mainRunLoop addTimer:ticker forMode:NSRunLoopCommonModes];
    [NSApp run];
    [ticker invalidate];
    if (state->evidence && !state->passed) {
        auto receipt = state->frame ? state->frame->presentation : nullptr;
        if (state->error.empty()) state->error = "probe window closed before presentation";
        NSDictionary *diagnostics = @{
            @"source_sha": @PT_SHA, @"backend": @"metal", @"passed": @NO,
            @"error": [NSString stringWithUTF8String:state->error.c_str()],
            @"device": state->context.device.name, @"screens": @(NSScreen.screens.count),
            @"app_active": @(NSApp.active), @"window_visible": @(window.visible),
            @"window_number": @(window.windowNumber), @"window_key": @(window.keyWindow),
            @"window_minimized": @(window.miniaturized), @"occlusion_state": @(window.occlusionState),
            @"occlusion_visible": @((window.occlusionState & NSWindowOcclusionStateVisible) != 0),
            @"window_points": @[@(view.bounds.size.width), @(view.bounds.size.height)],
            @"drawable_pixels": @[@(view.drawableSize.width), @(view.drawableSize.height)],
            @"draw_attempts": @(state->drawAttempts), @"delegate_callbacks": @(state->drawCallbacks),
            @"missing_drawables": @(state->missingDrawables), @"submitted": @(state->submissions),
            @"last_drawable_id": @(state->lastDrawableID), @"last_command_status": @(state->lastCommandStatus),
            @"dropped_or_unacknowledged_retries": @(state->retries),
            @"zero_timestamp_callbacks_on_retry": @(state->zeroTimeCallbacks),
            @"active_frame_received_callback": @(receipt && receipt->called.load()),
            @"active_frame_presented_time": @(receipt ? receipt->time.load() : 0)};
        NSData *json = [NSJSONSerialization dataWithJSONObject:diagnostics options:NSJSONWritingPrettyPrinted error:nullptr];
        if (json) {
            std::cerr.write(static_cast<const char *>(json.bytes), json.length) << '\n';
            writeData(json, state->evidence, @"mt0-metal-window-failure.json");
        }
    }
    view.delegate = nil;
    // No new submissions can occur after the loop; drain the single owned command before teardown.
    if (state->frame) [state->frame->commands waitUntilCompleted];
    window.delegate = nil;
    [window orderOut:nil];
    [window close];
    if (!state->error.empty()) throw std::runtime_error(state->error);
    if (state->evidence && !state->passed) throw std::runtime_error("probe window closed before presentation");
    if (state->passed) std::cout << "Metal drawable verified in " << output << '\n';
    return 0;
}
} // namespace

int main(int argc, char **argv) {
    @autoreleasepool {
        try {
            std::string shader, scene = "cornell", mode;
            std::filesystem::path output, progressive_test, lifecycle_test;
            bool pattern = false, diagnostics = false;
            for (int i = 1; i < argc; ++i) {
                const std::string arg = argv[i];
                if (arg == "--version" && argc == 2) {
                    std::cout << PT_SHA << ' ' << PT_CONFIG << '\n';
                    return 0;
                }
                if (arg == "--help" && argc == 2) {
                    std::cout << "pt_metal_viewer [--development-shader FILE] [--diagnostics] [--lifecycle-test DIR | --progressive-test DIR | --self-test DIR | --first-hit MODE --scene NAME]\n";
                    return 0;
                }
                if (arg == "--probe-window") pattern = true;
                else if (arg == "--diagnostics") diagnostics = true;
                else if (arg == "--lifecycle-test" && i + 1 < argc) lifecycle_test = argv[++i];
                else if (arg == "--progressive-test" && i + 1 < argc) progressive_test = argv[++i];
                else if (arg == "--self-test" && i + 1 < argc) output = argv[++i];
                else if (arg == "--first-hit" && i + 1 < argc) mode = argv[++i];
                else if (arg == "--scene" && i + 1 < argc) scene = argv[++i];
                else if (arg == "--development-shader" && i + 1 < argc) shader = argv[++i];
                else throw std::runtime_error("unknown or incomplete argument: " + arg);
            }
            if (!output.empty() || !mode.empty() || pattern) {
                if (!progressive_test.empty() || !lifecycle_test.empty()) throw std::invalid_argument("choose one window test");
                return runWindow(shader, output, scene, mode);
            }
            if (!progressive_test.empty() && !lifecycle_test.empty()) throw std::invalid_argument("choose one window test");
            return run_progressive_viewer(shader, progressive_test, lifecycle_test, diagnostics);
        } catch (const std::exception &error) {
            std::cerr << "pt_metal_viewer: " << error.what() << '\n';
            return 1;
        }
    }
}
