#include "window_receipt.hpp"
#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <csignal>
#include <stdexcept>
#include <string>
#include <vector>

namespace {
void require(bool condition, const std::string& reason) {
    if (!condition) throw std::runtime_error("window compositor: " + reason);
}

bool awake_key(NSWindow* window) {
    auto display = [window.screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
    return NSApp.active && window.keyWindow && window.visible && window.onActiveSpace &&
           !window.miniaturized && (window.occlusionState & NSWindowOcclusionStateVisible) &&
           display && CGDisplayIsOnline(display) && CGDisplayIsActive(display) && !CGDisplayIsAsleep(display);
}

void capture(NSInteger windowID, NSURL* png) {
    NSTask* task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/sbin/screencapture"];
    task.arguments = @[@"-x", @"-o", @"-a", @"-t", @"png", [NSString stringWithFormat:@"-l%ld", (long)windowID], png.path];
    auto done = dispatch_semaphore_create(0);
    task.terminationHandler = ^(NSTask*) { dispatch_semaphore_signal(done); };
    NSError* error = nil;
    if (![task launchAndReturnError:&error])
        throw std::runtime_error(error.localizedDescription.UTF8String ?: "screencapture launch failed");
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 4*NSEC_PER_SEC))) {
        [task terminate];
        if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC/4)) && task.running)
            kill(task.processIdentifier, SIGKILL);
        [task waitUntilExit];
        throw std::runtime_error("window compositor: scoped screencapture timed out");
    }
    require(task.terminationStatus == 0, "screencapture exit " + std::to_string(task.terminationStatus));
}
} // namespace

NSDictionary* verify_composited_window(MTKView* view, NSURL* evidenceDir, id<MTLBuffer> drawableBytes,
                                       NSUInteger stride, NSUInteger width, NSUInteger height) {
    NSWindow* window = view.window;
    require(NSThread.isMainThread && window.windowNumber > 0 && awake_key(window), "requires own awake key window");
    require(CGPreflightScreenCaptureAccess(), "screen capture permission unavailable");
    require(width >= 32 && height >= 32 && width <= 8192 && height <= 8192 &&
            drawableBytes.contents && stride >= width*4 && height <= drawableBytes.length / stride,
            "invalid completed drawable readback");
    const NSRect frame = window.frame;
    const NSRect content = [window convertRectToScreen:[view convertRect:view.bounds toView:nil]];
    const CGFloat scale = window.backingScaleFactor;
    require(NSContainsRect(window.screen.frame, content) && std::abs(content.size.width*scale-width) <= 1 &&
            std::abs(content.size.height*scale-height) <= 1, "view and drawable size or on-screen scope changed");
    NSURL* png = [evidenceDir URLByAppendingPathComponent:
        [NSString stringWithFormat:@"composited-window-%@.png", NSUUID.UUID.UUIDString]];
    const NSInteger windowID = window.windowNumber;
    capture(windowID, png);
    require(awake_key(window) && window == view.window && windowID == window.windowNumber &&
            NSEqualRects(frame, window.frame) && NSEqualRects(content, [window convertRectToScreen:
            [view convertRect:view.bounds toView:nil]]), "window changed during capture");
    CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)png, nullptr);
    CGImageRef image = source ? CGImageSourceCreateImageAtIndex(source, 0, nullptr) : nullptr;
    if (source) CFRelease(source);
    require(image, "failed to decode own window PNG");
    const size_t w=CGImageGetWidth(image), h=CGImageGetHeight(image);
    const long left=std::lround((NSMinX(content)-NSMinX(frame))*scale);
    const long top=std::lround((NSMaxY(frame)-NSMaxY(content))*scale);
    const bool mapped=w<=8192 && h<=8192 && std::abs(double(w)-frame.size.width*scale)<=1 &&
                      std::abs(double(h)-frame.size.height*scale)<=1 && left>=0 && top>=0 &&
                      size_t(left)+width<=w && size_t(top)+height<=h;
    if (!mapped) CGImageRelease(image);
    require(mapped, "PNG frame " + std::to_string(w) + "x" + std::to_string(h) + " disagrees with drawable");
    std::vector<uint8_t> rgba(w*h*4);
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    auto bitmap = CGBitmapContextCreate(rgba.data(), w,h,8,w*4,srgb,
        kCGImageAlphaPremultipliedLast | static_cast<uint32_t>(kCGBitmapByteOrder32Big));
    CGColorSpaceRelease(srgb);
    if (bitmap) {
        CGContextSetBlendMode(bitmap,kCGBlendModeCopy);
        CGContextDrawImage(bitmap,CGRectMake(0,0,w,h),image);
        CGContextRelease(bitmap);
    }
    CGImageRelease(image);
    require(bitmap != nullptr, "cannot convert screenshot to sRGB");
    const auto* bytes=static_cast<const uint8_t*>(drawableBytes.contents);
    unsigned count=0, maxError=0, sum=0;
    std::array<int,3> low{255,255,255}, high{};
    // Choose samples from the drawable alone to avoid selecting passing screenshot pixels.
    // Within one pixel of a sharp edge compositor resampling can change the coverage.
    for (unsigned row=0; row<20; ++row) for (unsigned col=0; col<20; ++col) {
        const size_t x=((2*col+1)*width)/40, y=((2*row+1)*height)/40;
        if (x==0 || y==0 || x+1>=width || y+1>=height) continue;
        const auto* ref=bytes+y*stride+x*4;
        int gradient=0;
        for (int c=0;c<3;++c) for (auto neighbor : {ref-4,ref+4,ref-stride,ref+stride})
            gradient=std::max(gradient,std::abs(int(ref[c])-neighbor[c]));
        if (gradient>12) continue;
        ++count;
        const auto* pixel=rgba.data()+4*((size_t(top)+y)*w+size_t(left)+x);
        for (int c=0;c<3;++c) {
            const int expected=ref[2-c];
            low[c]=std::min(low[c],expected); high[c]=std::max(high[c],expected);
            const unsigned delta=std::abs(int(pixel[c])-expected);
            maxError=std::max(maxError,delta); sum+=delta;
        }
    }
    const int span=std::max({high[0]-low[0],high[1]-low[1],high[2]-low[2]});
    require(count>=100 && span>=32 && maxError<=4, "reference span " + std::to_string(span) +
        ", samples " + std::to_string(count) + ", max sRGB code error " + std::to_string(maxError) +
        " (limit 4), screenshot " + png.path.UTF8String);
    return @{@"method":@"screencapture-own-window", @"file":png.path, @"window_id":@(windowID),
             @"png_pixels":@[@(w),@(h)], @"content_xy":@[@(left),@(top)], @"samples":@(count),
             @"reference_span":@(span), @"max_srgb_code_error":@(maxError),
             @"mean_absolute_srgb_code_error":@(double(sum)/(3*count)), @"tolerance_codes":@4};
}
