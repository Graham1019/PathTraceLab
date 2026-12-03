#include "window_receipt.hpp"
#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#import <CommonCrypto/CommonDigest.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <csignal>
#include <stdexcept>
#include <string>
#include <vector>
#include <unistd.h>

namespace {
void require(bool condition, const std::string& reason) {
    if (!condition) throw std::runtime_error("window compositor: " + reason);
}

bool awake_visible(NSWindow* window) {
    auto display = [window.screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
    return window.visible && window.onActiveSpace &&
           !window.miniaturized && (window.occlusionState & NSWindowOcclusionStateVisible) &&
           display && CGDisplayIsOnline(display) && CGDisplayIsActive(display) && !CGDisplayIsAsleep(display);
}

struct UpperWindow {
    CGRect frame;
    CGWindowID id;
    pid_t pid;
    NSInteger layer;
    CGFloat alpha;
};

struct WindowStack {
    CGRect frame = CGRectNull;
    std::vector<UpperWindow> occluders;
    bool appActive;
    bool key;
};

WindowStack window_stack(NSWindow* window) {
    WindowStack stack{CGRectNull, {}, bool(NSApp.active), bool(window.keyWindow)};
    const auto target = static_cast<CGWindowID>(window.windowNumber);
    const auto options = kCGWindowListOptionOnScreenAboveWindow | kCGWindowListOptionIncludingWindow;
    NSArray *rows = CFBridgingRelease(CGWindowListCopyWindowInfo(options, target));
    require(rows != nil, "WindowServer window ordering unavailable");
    for (NSDictionary *row in rows) {
        // Read only bounding rectangles, opacity and identity. No pixels, titles
        // or process names of overlapping windows enter the evidence.
        NSNumber *idNumber = row[(__bridge NSString *)kCGWindowNumber];
        NSDictionary *bounds = row[(__bridge NSString *)kCGWindowBounds];
        CGRect frame{};
        require(idNumber && bounds && CGRectMakeWithDictionaryRepresentation(
            (__bridge CFDictionaryRef)bounds, &frame), "missing WindowServer window geometry");
        NSNumber *alpha = row[(__bridge NSString *)kCGWindowAlpha];
        if (idNumber.unsignedIntValue == target) {
            NSNumber *pid = row[(__bridge NSString *)kCGWindowOwnerPID];
            NSNumber *onscreen = row[(__bridge NSString *)kCGWindowIsOnscreen];
            require(pid && pid.intValue == getpid() && onscreen.boolValue && alpha.doubleValue >= 0.999 &&
                    !CGRectIsEmpty(frame), "own window not onscreen and opaque in WindowServer");
            stack.frame = frame;
            break;
        }
        if ((!alpha || alpha.doubleValue > 0) && !CGRectIsEmpty(frame)) {
            NSNumber *pid = row[(__bridge NSString *)kCGWindowOwnerPID];
            NSNumber *layer = row[(__bridge NSString *)kCGWindowLayer];
            stack.occluders.push_back({frame, idNumber.unsignedIntValue, pid.intValue,
                                      layer.integerValue, alpha ? alpha.doubleValue : -1});
        }
    }
    require(!CGRectIsNull(stack.frame), "own window absent from WindowServer ordering");
    // Include a one-point margin around overlapping window edges. Treat every
    // nonzero-alpha rectangle as potentially opaque, including our own panels.
    stack.occluders.erase(std::remove_if(stack.occluders.begin(), stack.occluders.end(),
        [&](const UpperWindow& w) { return !CGRectIntersectsRect(stack.frame, CGRectInset(w.frame, -1, -1)); }),
        stack.occluders.end());
    return stack;
}

bool covered(const WindowStack& stack, CGPoint screenPoint) {
    return std::any_of(stack.occluders.begin(), stack.occluders.end(),
        [screenPoint](const UpperWindow& w) { return CGRectContainsPoint(CGRectInset(w.frame,-1,-1), screenPoint); });
}

// Describe at most four distinct intersecting windows; omit titles and other application metadata.
std::string describe_overlap(const WindowStack& before, const WindowStack& after) {
    std::vector<CGWindowID> seen;
    std::string detail;
    for (auto *stack : {&before, &after}) {
        for (const auto& w : stack->occluders) {
            if (std::find(seen.begin(), seen.end(), w.id) != seen.end()) continue;
            seen.push_back(w.id);
            NSString *entry = [NSString stringWithFormat:@" [pid=%d layer=%ld alpha=%.3f bounds=(%.1f,%.1f,%.1f,%.1f)]",
                int(w.pid), long(w.layer), w.alpha, w.frame.origin.x, w.frame.origin.y,
                w.frame.size.width, w.frame.size.height];
            detail += entry.UTF8String;
            if (seen.size() == 4) return detail;
        }
    }
    return detail;
}

using RGB8=std::array<uint8_t,3>;

bool draw_rgba8(CGImageRef image, CGColorSpaceRef colorSpace, std::vector<uint8_t>& bytes) {
    const size_t w=CGImageGetWidth(image), h=CGImageGetHeight(image);
    CGContextRef ctx=CGBitmapContextCreate(bytes.data(),w,h,8,w*4,colorSpace,
        kCGImageAlphaPremultipliedLast | static_cast<uint32_t>(kCGBitmapByteOrder32Big));
    if (!ctx) return false;
    CGContextSetBlendMode(ctx,kCGBlendModeCopy);
    CGContextDrawImage(ctx,CGRectMake(0,0,w,h),image);
    CGContextRelease(ctx);
    return true;
}

RGB8 forward_codes(const RGB8& src, CGColorSpaceRef srgb, CGColorSpaceRef destination) {
    const CGFloat unit[]={src[0]/255.,src[1]/255.,src[2]/255.,1};
    CGColorRef input=CGColorCreate(srgb,unit);
    require(input,"cannot construct drawable sRGB reference");
    CGColorRef converted=CGColorCreateCopyByMatchingToColorSpace(destination,kCGRenderingIntentRelativeColorimetric,
                                                                 input,nullptr);
    CGColorRelease(input);
    const CGFloat *values=converted ? CGColorGetComponents(converted) : nullptr;
    const bool valid=values && CGColorGetNumberOfComponents(converted)==4 &&
                     std::isfinite(values[0]) && std::isfinite(values[1]) && std::isfinite(values[2]);
    RGB8 out{};
    if (valid)
        for (int i=0;i<3;++i) out[i]=uint8_t(std::lround(255*std::clamp(double(values[i]),0.,1.)));
    if (converted) CGColorRelease(converted);
    require(valid,"ColorSync could not match drawable sRGB into the captured RGB profile");
    return out;
}

NSArray* rgb_triplet(const RGB8& x) { return @[@(x[0]),@(x[1]),@(x[2])]; }

NSString* profile_hash(NSData* profile) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(profile.bytes,static_cast<CC_LONG>(profile.length),digest);
    NSMutableString *value=[NSMutableString stringWithCapacity:sizeof(digest)*2];
    for (unsigned char byte : digest) [value appendFormat:@"%02x",unsigned(byte)];
    return value;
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
                                       NSUInteger stride, NSUInteger width, NSUInteger height, bool presented) {
    NSWindow* window = view.window;
    require(NSThread.isMainThread && window.windowNumber > 0 && awake_visible(window),
            "requires visible active-space window on an awake display");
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
    const auto before = window_stack(window);
    require(std::abs(CGRectGetWidth(before.frame)-NSWidth(frame)) <= 1 &&
            std::abs(CGRectGetHeight(before.frame)-NSHeight(frame)) <= 1,
            "WindowServer frame size disagrees with AppKit");
    capture(windowID, png);
    const auto after = window_stack(window);
    require(CGRectEqualToRect(before.frame, after.frame) && awake_visible(window) && window == view.window && windowID == window.windowNumber &&
            NSEqualRects(frame, window.frame) && NSEqualRects(content, [window convertRectToScreen:
            [view convertRect:view.bounds toView:nil]]), "window changed during capture");
    CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)png, nullptr);
    CGImageRef image = source ? CGImageSourceCreateImageAtIndex(source, 0, nullptr) : nullptr;
    NSDictionary *properties=source ? CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source,0,nullptr)) : nil;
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
    CGColorSpaceRef sourceSpace=CGImageGetColorSpace(image);
    NSColorSpace *pngSpace=sourceSpace && CGColorSpaceGetModel(sourceSpace)==kCGColorSpaceModelRGB
        ? [[NSColorSpace alloc] initWithCGColorSpace:sourceSpace] : nil;
    const auto sampleDepth=CGImageGetBitsPerComponent(image);
    if (!pngSpace || sampleDepth!=8) CGImageRelease(image);
    require(pngSpace && sampleDepth==8,"PNG must carry an 8-bit RGB color space");
    NSString *profileName=properties[(__bridge NSString *)kCGImagePropertyProfileName] ?: pngSpace.localizedName;
    NSData *profile=CFBridgingRelease(CGColorSpaceCopyICCData(pngSpace.CGColorSpace));
    std::vector<uint8_t> native(w*h*4), inverse(w*h*4);
    CGColorSpaceRef srgb=NSColorSpace.sRGBColorSpace.CGColorSpace;
    bool decoded=draw_rgba8(image,pngSpace.CGColorSpace,native) && draw_rgba8(image,srgb,inverse);
    CGImageRelease(image);
    require(decoded && profile.length>0 && profile.length<=UINT32_MAX,"cannot decode screenshot in its ICC RGB space");
    const auto* bytes=static_cast<const uint8_t*>(drawableBytes.contents);
    // Dithering an 8-bit display conversion can round adjacent samples to different
    // codes. Compare in the captured code space; inverse mapping can amplify a
    // one-code P3 quantization error to several sRGB codes near a gamut boundary.
    constexpr unsigned nativeTolerance=2;
    unsigned count=0, uncovered=0, overlapped=0, excludedEdges=0;
    unsigned nativeMax=0, inverseMax=0, nativeSum=0, inverseSum=0;
    NSDictionary *worstNative=nil, *worstInverse=nil;
    std::array<int,3> low{255,255,255}, high{};
    // Choose samples from the drawable alone to avoid selecting passing screenshot pixels.
    // Within one pixel of a sharp edge compositor resampling can change the coverage.
    for (unsigned row=0; row<20; ++row) for (unsigned col=0; col<20; ++col) {
        const size_t x=((2*col+1)*width)/40, y=((2*row+1)*height)/40;
        if (x==0 || y==0 || x+1>=width || y+1>=height) continue;
        // WindowServer's frame uses top-left logical coordinates. Cropping from
        // that same frame in screenshot pixels also works across scaled displays.
        const CGPoint global=CGPointMake(CGRectGetMinX(before.frame)+(left+x+0.5)/scale,
                                         CGRectGetMinY(before.frame)+(top+y+0.5)/scale);
        const bool overlaps=covered(before,global) || covered(after,global);
        if (overlaps) {
            ++overlapped;
            if (!presented) continue;
        }
        const auto* ref=bytes+y*stride+x*4;
        int gradient=0;
        for (int c=0;c<3;++c) for (auto neighbor : {ref-4,ref+4,ref-stride,ref+stride})
            gradient=std::max(gradient,std::abs(int(ref[c])-neighbor[c]));
        if (gradient>12) { ++excludedEdges; continue; }
        ++count;
        if (!overlaps) ++uncovered;
        const size_t offset=4*((size_t(top)+y)*w+size_t(left)+x);
        const RGB8 drawable{ref[2],ref[1],ref[0]};
        const RGB8 expected=forward_codes(drawable,srgb,pngSpace.CGColorSpace);
        const RGB8 actual{native[offset],native[offset+1],native[offset+2]};
        const RGB8 inverted{inverse[offset],inverse[offset+1],inverse[offset+2]};
        unsigned dn=0, di=0;
        for (int c=0;c<3;++c) {
            low[c]=std::min(low[c],int(drawable[c])); high[c]=std::max(high[c],int(drawable[c]));
            const unsigned n=std::abs(int(actual[c])-expected[c]), i=std::abs(int(inverted[c])-drawable[c]);
            dn=std::max(dn,n); di=std::max(di,i); nativeSum+=n; inverseSum+=i;
        }
        if (!worstNative || dn>nativeMax || di>inverseMax) {
            NSDictionary *probe=@{@"drawable_xy":@[@(x),@(y)],@"drawable_srgb8":rgb_triplet(drawable),
                @"expected_png_rgb8":rgb_triplet(expected),@"actual_png_rgb8":rgb_triplet(actual),
                @"inverse_srgb8":rgb_triplet(inverted),@"native_max_error":@(dn),@"inverse_max_error":@(di)};
            if (!worstNative || dn>nativeMax) { worstNative=probe; nativeMax=dn; }
            if (!worstInverse || di>inverseMax) { worstInverse=probe; inverseMax=di; }
        }
    }
    const int span=std::max({high[0]-low[0],high[1]-low[1],high[2]-low[2]});
    NSString *type=presented ? @"positive-presented-time-plus-window-surface" : @"uncovered-windowserver-samples";
    if (count<100 || span<32 || nativeMax>nativeTolerance)
        throw std::runtime_error("window compositor: " + std::string(type.UTF8String) +
            ", reference span " + std::to_string(span) + ", compared samples " + std::to_string(count) +
            ", uncovered samples " + std::to_string(uncovered) + ", overlapping grid points " + std::to_string(overlapped) +
            ", sharp-edge exclusions " + std::to_string(excludedEdges) + ", overlapping windows before/after " +
            std::to_string(before.occluders.size()) + "/" + std::to_string(after.occluders.size()) +
            describe_overlap(before,after) + ", active/key before " + std::to_string(before.appActive) + "/" +
            std::to_string(before.key) + ", PNG profile " + (profileName.UTF8String ?: "RGB") +
            ", native code error " + std::to_string(nativeMax) + " (limit " + std::to_string(nativeTolerance) +
            "), inverse sRGB diagnostic " + std::to_string(inverseMax) +
            ", worst native " + (worstNative.description.UTF8String ?: "none") +
            ", worst inverse " + (worstInverse.description.UTF8String ?: "none") + ", screenshot " + png.path.UTF8String);
    return @{@"method":@"screencapture-own-window", @"evidence_type":type, @"file":png.path, @"window_id":@(windowID),
             @"positive_presented_time":@(presented), @"uncovered_samples":@(uncovered),
             @"sample_points_overlapped":@(overlapped),
             @"owner_pid":@(getpid()), @"app_active_before":@(before.appActive), @"window_key_before":@(before.key),
             @"app_active_after":@(after.appActive), @"window_key_after":@(after.key),
             @"overlapping_rectangles_before":@(before.occluders.size()),
             @"overlapping_rectangles_after":@(after.occluders.size()),
             @"sample_points_excluded_covered":@(presented ? 0u : overlapped), @"sample_points_excluded_sharp_edges":@(excludedEdges),
             @"png_pixels":@[@(w),@(h)], @"content_xy":@[@(left),@(top)], @"samples":@(count),
             @"reference_span":@(span), @"comparison_space":@"captured PNG encoded RGB",
             @"reference_conversion":@"ColorSync relative colorimetric sRGB to PNG ICC; nearest 8-bit code",
             @"png_profile":profileName ?: @"RGB", @"png_bits_per_component":@(sampleDepth),
             @"quartz_icc_bytes":@(profile.length), @"quartz_icc_sha256":profile_hash(profile),
             @"max_native_code_error":@(nativeMax), @"mean_absolute_native_code_error":@(double(nativeSum)/(3*count)),
             @"native_tolerance_codes":@(nativeTolerance), @"worst_native_sample":worstNative,
             @"inverse_srgb_max_code_error":@(inverseMax), @"inverse_srgb_mean_absolute_error":@(double(inverseSum)/(3*count)),
             @"worst_inverse_srgb_sample":worstInverse};
}
