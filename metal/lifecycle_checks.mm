#include "lifecycle_checks.hpp"
#include "path_film.hpp"
#include "pt_version.hpp"
#include <zlib.h>
#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <cstring>
#include <fstream>
#include <sstream>
#include <stdexcept>

namespace pt::metal {
namespace {
using Clock = std::chrono::steady_clock;
using State = LifecycleState;
namespace fs = std::filesystem;

void check(bool ok, const std::string& msg) {
    if (!ok) throw std::runtime_error("MT4 lifecycle: " + msg);
}
NSString* ns(const std::string& text) { return [NSString stringWithUTF8String:text.c_str()]; }
NSURL* url(const fs::path& p) {
    return [NSURL fileURLWithFileSystemRepresentation:p.c_str() isDirectory:NO relativeToURL:nil];
}
void json_file(const fs::path& p, NSDictionary* report) {
    NSError* error = nil;
    NSData* data = [NSJSONSerialization dataWithJSONObject:report options:NSJSONWritingPrettyPrinted error:&error];
    if (!data || ![data writeToURL:url(p) options:NSDataWritingAtomic error:&error])
        throw std::runtime_error(error.localizedDescription.UTF8String ?: "cannot write lifecycle evidence");
}

NSControl* control(NSPanel* panel, NSString* identifier) {
    for (NSView* view in panel.contentView.subviews)
        if ([view.identifier isEqualToString:identifier] && [view isKindOfClass:NSControl.class])
            return (NSControl*)view;
    throw std::runtime_error(std::string("missing native control ") + identifier.UTF8String);
}
void send_action(NSControl* c) {
    check(c.enabled && c.action && [NSApp sendAction:c.action to:c.target from:c], "native control action unavailable");
}
void choose(NSPanel* panel, NSString* id, NSString* title) {
    NSPopUpButton* popup = (NSPopUpButton*)control(panel, id);
    check([popup isKindOfClass:NSPopUpButton.class] && [popup itemWithTitle:title], "missing popup item");
    [popup selectItemWithTitle:title];
    send_action(popup);
}
void slide(NSPanel* panel, NSString* id, double value) {
    NSSlider* slider = (NSSlider*)control(panel, id);
    check([slider isKindOfClass:NSSlider.class] && value >= slider.minValue && value <= slider.maxValue,
          "slider range or type");
    slider.doubleValue = value;
    send_action(slider);
}
void click(NSPanel* panel, NSString* id) {
    NSButton* button = (NSButton*)control(panel, id);
    check([button isKindOfClass:NSButton.class] && button.enabled, "button unavailable");
    [button performClick:nil];
}

// Send input only to this window. No global event tap, cursor warp, or AX permission.
NSDictionary* orbit_and_zoom(NSWindow* window, MTKView* view, NSMutableArray* mouse_events) {
    [window makeKeyAndOrderFront:nil];
    [window makeFirstResponder:view];
    const NSPoint start = [view convertPoint:NSMakePoint(NSMidX(view.bounds), NSMidY(view.bounds)) toView:nil];
    // When another app is active, NSWindow may use a synthetic mouse-down for
    // activation and swallow the drag sequence. Resolve AppKit's actual hit view
    // and exercise its native responder methods with window-local NSEvents.
    NSView* content = window.contentView;
    auto mouse = [&](NSEventType type, int step) {
        NSPoint p = NSMakePoint(start.x + 4 * step, start.y + 2 * step);
        NSEvent* e = [NSEvent mouseEventWithType:type location:p modifierFlags:0
                  timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:window.windowNumber context:nil
                  eventNumber:100 + step clickCount:1 pressure:0.7];
        check(e && e.type == type && e.windowNumber == window.windowNumber, "native mouse event target");
        const NSPoint local = [content convertPoint:e.locationInWindow fromView:nil];
        // hitTest: takes a point in its receiver's superview coordinates.
        const NSPoint hitPoint = content.superview ? [content convertPoint:local toView:content.superview] : local;
        NSView* target = [content hitTest:hitPoint];
        [mouse_events addObject:@{@"delivery":@"hit-tested native mouse responder", @"type":@(e.type),
            @"window":@(e.windowNumber), @"window_is_key":@(window.isKeyWindow), @"app_is_active":@(NSApp.active),
            @"window_xy":@[@(e.locationInWindow.x),@(e.locationInWindow.y)], @"content_xy":@[@(local.x),@(local.y)],
            @"hit_class":target ? NSStringFromClass(target.class) : @"none", @"matches_film_view":@(target == view)}];
        check(target == view && [target isKindOfClass:NSClassFromString(@"PTFilmView")],
              "native mouse event did not hit the active PTFilmView");
        if (type == NSEventTypeLeftMouseDown) [target mouseDown:e];
        else if (type == NSEventTypeLeftMouseDragged) [target mouseDragged:e];
        else [target mouseUp:e];
    };
    mouse(NSEventTypeLeftMouseDown, 0);
    for (int i = 1; i <= 7; ++i) mouse(NSEventTypeLeftMouseDragged, i);
    mouse(NSEventTypeLeftMouseUp, 7);
    CGEventRef wheel = CGEventCreateScrollWheelEvent(nullptr, kCGScrollEventUnitPixel, 1, 24);
    check(wheel != nullptr, "create local wheel event");
    const NSPoint screen = [window convertPointToScreen:start];
    CGEventSetLocation(wheel, CGPointMake(screen.x, NSMaxY(NSScreen.screens.firstObject.frame) - screen.y));
    CGEventSetIntegerValueField(wheel, kCGMouseEventWindowUnderMousePointer, window.windowNumber);
    CGEventSetIntegerValueField(wheel, kCGMouseEventWindowUnderMousePointerThatCanHandleThisEvent, window.windowNumber);
    CGEventSetIntegerValueField(wheel, kCGScrollWheelEventPointDeltaAxis1, 24);
    NSEvent* event = [NSEvent eventWithCGEvent:wheel];
    CFRelease(wheel);
    check(event && event.type == NSEventTypeScrollWheel, "create local Cocoa wheel event");
    // A locally synthesized CG scroll event has no AppKit window routing record.
    // Deliver the real NSEvent to the same responder AppKit uses for this view.
    [view scrollWheel:event];
    return @{@"delivery":@"MTKView scrollWheel:", @"type":@(event.type),
        @"precise":@(event.hasPreciseScrollingDeltas), @"scrolling_delta_y":@(event.scrollingDeltaY),
        @"cg_point_delta_y":@(CGEventGetIntegerValueField(event.CGEvent,kCGScrollWheelEventPointDeltaAxis1)),
        @"target_window":@(window.windowNumber)};
}

std::uint32_t big32(const std::uint8_t* p) {
    return (std::uint32_t(p[0]) << 24) | (std::uint32_t(p[1]) << 16) | (std::uint32_t(p[2]) << 8) | p[3];
}
// The CPU exporter writes truecolor RGB8 with byte filter zero. zlib independently
// decompresses the IDAT stream, leaving exactly the displayed top-down RGB codes.
std::vector<std::uint8_t> png_rows(const fs::path& path, int w, int h) {
    NSData* data = [NSData dataWithContentsOfURL:url(path)];
    const auto* p = static_cast<const std::uint8_t*>(data.bytes);
    const std::size_t length = data.length;
    const std::uint8_t signature[]{137,80,78,71,13,10,26,10};
    check(length > 8 && std::memcmp(p, signature, 8) == 0, "saved PNG signature");
    std::vector<std::uint8_t> compressed;
    bool header = false, end = false;
    std::size_t i = 8;
    while (i + 12 <= length) {
        const std::size_t bytes = big32(p + i);
        check(bytes <= length - i - 12, "saved PNG truncated chunk");
        const auto* kind = p + i + 4;
        const auto* payload = kind + 4;
        check(crc32(0, kind, static_cast<uInt>(bytes + 4)) == big32(payload + bytes), "saved PNG CRC");
        if (!std::memcmp(kind, "IHDR", 4)) {
            check(bytes == 13 && big32(payload) == unsigned(w) && big32(payload+4) == unsigned(h) &&
                  payload[8] == 8 && payload[9] == 2 && payload[12] == 0, "saved PNG dimensions/format");
            header = true;
        } else if (!std::memcmp(kind, "IDAT", 4)) {
            compressed.insert(compressed.end(), payload, payload + bytes);
        } else if (!std::memcmp(kind, "IEND", 4)) {
            end = true;
        }
        i += 12 + bytes;
    }
    check(i == length && header && end && !compressed.empty(), "saved PNG chunks");
    const std::size_t stride = 1 + 3 * std::size_t(w);
    std::vector<std::uint8_t> raw(stride * h);
    uLongf actual = raw.size();
    check(uncompress(raw.data(), &actual, compressed.data(), compressed.size()) == Z_OK && actual == raw.size(),
          "saved PNG decompression");
    for (int y = 0; y < h; ++y) check(!raw[y * stride], "saved PNG unsupported scanline filter");
    return raw;
}

NSDictionary* verify_saved(const fs::path& dir, const State& ticket, const std::string& stem) {
    NSData* data = [NSData dataWithContentsOfURL:url(dir / (stem+".json"))];
    check(data != nil, "missing save metadata");
    NSDictionary* j = [NSJSONSerialization JSONObjectWithData:data options:0 error:nullptr];
    check([j isKindOfClass:NSDictionary.class], "saved JSON type");
    NSDictionary* expected = @{@"source_sha":@PT_SHA, @"backend":@"metal", @"scene":@"gallery", @"integrator":@"mis",
        @"generation":@(ticket.inflight_generation), @"request":@(ticket.request), @"spp":@(ticket.inflight_spp),
        @"sample_first":@0, @"sample_end":@(ticket.inflight_spp),
        @"width":@(ticket.width), @"height":@(ticket.height), @"seed":@(ticket.settings.seed),
        @"path_samples":@(std::uint64_t(ticket.width) * ticket.height * ticket.inflight_spp),
        @"nonfinite_count":@0, @"accumulation":@"float32-linear-rgb", @"summation":@"kahan"};
    for (NSString* key in expected)
        check([j[key] isEqual:expected[key]], std::string("save identity ") + key.UTF8String);
    auto parameter = [&](NSString* key, double value) {
        check(j[key] && std::abs([j[key] doubleValue] - value) < 1e-8, std::string("save parameter ") + key.UTF8String);
    };
    parameter(@"yaw", ticket.settings.yaw);
    parameter(@"pitch", ticket.settings.pitch);
    parameter(@"zoom", ticket.settings.zoom);
    parameter(@"gallery_roughness", ticket.settings.galleryRoughness);
    parameter(@"display_exposure_ev", ticket.exposure);
    const int w = ticket.width, h = ticket.height;
    const auto rgb = png_rows(dir / (stem+".png"), w, h);
    std::ifstream pfm(dir / (stem+".pfm"), std::ios::binary);
    std::string magic, dims, scale;
    std::getline(pfm, magic); std::getline(pfm, dims); std::getline(pfm, scale);
    check(magic == "PF" && dims == std::to_string(w)+" "+std::to_string(h) && scale == "-1.0", "saved PFM header");
    std::vector<float> linear(std::size_t(w) * h * 3);
    pfm.read(reinterpret_cast<char*>(linear.data()), static_cast<std::streamsize>(linear.size() * sizeof(float)));
    check(pfm.good() && pfm.peek() == EOF, "saved PFM payload length");
    int max_error = 0;
    float peak = 0;
    for (int y = 0; y < h; ++y) {
        for (int x = 0; x < 3*w; ++x) {
            const double v = linear[std::size_t(h-1-y)*3*w+x];
            check(std::isfinite(v) && v >= 0, "saved PFM linear finite pixel");
            peak = std::max(peak, static_cast<float>(v));
            const double mapped = v/(v+std::exp2(-ticket.exposure));
            const double encoded = mapped <= 0.0031308 ? 12.92*mapped : 1.055*std::pow(mapped,1/2.4)-0.055;
            const int diff = std::abs(int(std::lround(255*encoded)) - int(rgb[std::size_t(y)*(1+3*w)+1+x]));
            max_error = std::max(max_error,diff);
        }
    }
    check(peak > 1 && max_error <= 1, "saved PNG disagrees with independently transformed linear HDR");
    return @{@"generation":@(ticket.inflight_generation), @"spp":@(ticket.inflight_spp),
        @"width":@(w), @"height":@(h), @"peak_hdr":@(peak), @"max_png_code_error":@(max_error),
        @"png":ns(stem+".png"), @"pfm":ns(stem+".pfm"), @"metadata":ns(stem+".json")};
}
} // namespace

struct LifecycleChecks::Impl {
    enum class Step { Warm, Holding, Latest, Roughness, Pausing, Paused, Resumed, Minimizing,
                      Hidden, Restored, Resized, Saving, SetOversize, Oversized, SavingRetained,
                      RestoreSameFilm, ReturnToPriorSize, AwaitCoalescedRequest, AllocationFailed,
                      SavingRecovery, RestoreNewFilm, CompletionFailure, SavingAfterCompletionFailure,
                      RecoveredAfterCompletionFailure, ReadyToClose, Closing };
    Step step = Step::Warm;
    fs::path dir;
    Clock::time_point start = Clock::now(), since = start;
    State first{}, baseline{}, ticket{};
    std::uint64_t latest_request{}, max_pixels{}, simulate_oom_after_generation{};
    bool hold = false, fail_allocation = false;
    const char* save_name = "lifecycle-save.png";
    NSMutableArray* events = [NSMutableArray new];
    NSDictionary* saved = nil;
    NSDictionary* retained_save = nil;
    NSDictionary* allocation_recovery_save = nil;
    NSDictionary* completion_recovery_save = nil;
    NSDictionary* wheel_event = nil;
    NSMutableArray* mouse_events = [NSMutableArray new];
    std::string failure;
    explicit Impl(fs::path d) : dir(std::move(d)) { fs::create_directories(dir); }

    void event(NSString* name, const State& s) {
        [events addObject:@{@"event":name, @"seconds":@(std::chrono::duration<double>(Clock::now()-start).count()),
            @"request":@(s.request), @"film":@(s.film_generation), @"published":@(s.published_generation),
            @"spp":@(s.spp), @"inflight_generation":@(s.inflight_generation), @"inflight_end_spp":@(s.inflight_spp),
            @"inflight_gpu_completed":@(s.inflight_gpu_completed), @"submissions":@(s.submissions),
            @"completions":@(s.completions), @"stale_drops":@(s.stale_drops), @"film_allocations":@(s.film_allocations),
            @"live_films":@(s.live_films), @"inflight":@(s.inflight), @"film_bytes":@(s.film_bytes),
            @"size":@[@(s.width),@(s.height)], @"drawable_suspended":@(s.drawable_suspended), @"paused":@(s.paused), @"exposure":@(s.exposure),
            @"scene":ns(s.settings.scene), @"estimator":@(int(s.settings.integrator)),
            @"roughness":@(s.settings.galleryRoughness), @"yaw":@(s.settings.yaw), @"pitch":@(s.settings.pitch),
            @"zoom":@(s.settings.zoom)}];
    }
    void report(const State& s, bool passed) {
        json_file(dir / "mt4-lifecycle.json", @{@"source_sha":@PT_SHA, @"configuration":@PT_CONFIG, @"backend":@"metal",
            @"passed":@(passed), @"error":ns(failure), @"events":events, @"saved":saved ?: @{},
            @"programmatic_oversize_pixels":@[@5120,@3456], @"oversize_saved":retained_save ?: @{},
            @"injected_allocation_failure_saved":allocation_recovery_save ?: @{},
            @"simulated_command_completion_oom_saved":completion_recovery_save ?: @{},
            @"wheel_event":wheel_event ?: @{}, @"mouse_events":mouse_events,
            @"max_inflight":@(s.max_inflight), @"max_live_films":@(s.max_live_films),
            @"max_film_bytes":@(s.max_film_bytes), @"max_observed_pixels":@(max_pixels),
            @"final_live_films":@(s.live_films), @"final_inflight":@(s.inflight),
            @"submissions":@(s.submissions), @"completions":@(s.completions),
            @"stale_drops":@(s.stale_drops), @"owner_acceptance":@"Pending"});
    }

    void tick(NSWindow* window, MTKView* view, NSPanel* panel, const State& s) {
        const auto now = Clock::now();
        check(now-start < std::chrono::seconds(110), "timeout in step "+std::to_string(static_cast<int>(step)));
        max_pixels = std::max(max_pixels, std::uint64_t(std::max(0,s.width))*std::max(0,s.height));
        check(s.inflight <= 1 && s.live_films <= 1 && s.max_inflight <= 1 && s.max_live_films <= 1,
              "more than one trace or generation alive");
        const bool active = s.inflight_spp && s.inflight_generation == s.request;
        const bool published = s.spp && s.published_generation == s.request && s.film_generation == s.request;
        switch (step) {
        case Step::Warm:
            if (!published || !active) return;
            first = s;
            event(@"old_generation_trace_committed",s);
            hold = true;
            choose(panel,@"pt.scene",@"Gallery");
            slide(panel,@"pt.roughness",0.54);
            choose(panel,@"pt.estimator",@"NEE");
            choose(panel,@"pt.scene",@"Lab");
            choose(panel,@"pt.scene",@"Gallery");
            choose(panel,@"pt.estimator",@"MIS");
            wheel_event = orbit_and_zoom(window,view,mouse_events);
            check([wheel_event[@"scrolling_delta_y"] doubleValue] != 0, "synthesized NSEvent reports zero scrollingDeltaY");
            step = Step::Holding;
            return;
        case Step::Holding:
            check(s.request > first.request + 2 && s.inflight_generation == first.inflight_generation &&
                  s.completions == first.completions && s.film_allocations == first.film_allocations,
                  "edits failed to coalesce behind retained old receipt");
            check(s.settings.scene == "gallery" && s.settings.integrator == Integrator::Mis &&
                  std::abs(s.settings.yaw) > 0 && std::abs(s.settings.pitch) > 0 && std::abs(s.settings.zoom-1) > 0,
                  "native controls, orbit or scroll did not reach latest settings");
            if (!s.inflight_gpu_completed) return;
            event(@"old_gpu_completed_receipt_withheld_after_native_edits",s);
            latest_request = s.request;
            hold = false;
            step = Step::Latest;
            return;
        case Step::Latest:
            if (!published || !active) return;
            check(s.request == latest_request && s.stale_drops > first.stale_drops &&
                  s.film_allocations == first.film_allocations+1, "intermediate Film allocated or stale completion accepted");
            event(@"latest_edit_published",s);
            baseline = s;
            slide(panel,@"pt.roughness",0.62);
            step = Step::Roughness;
            return;
        case Step::Roughness:
            if (!published || !active || s.request == baseline.request) return;
            check(std::abs(s.settings.galleryRoughness-0.62)<1e-6 && s.film_allocations == baseline.film_allocations+1,
                  "GGX roughness did not replace Film");
            event(@"roughness_new_generation",s);
            click(panel,@"pt.pause");
            step = Step::Pausing;
            return;
        case Step::Pausing:
            if (!s.paused || s.inflight || !published) return;
            baseline = s;
            slide(panel,@"pt.exposure",0.75);
            since = now;
            step = Step::Paused;
            return;
        case Step::Paused:
            check(s.paused && s.request == baseline.request && s.spp == baseline.spp &&
                  s.submissions == baseline.submissions && std::abs(s.exposure-0.75)<1e-6,
                  "exposure or pause changed the accumulation boundary");
            if (now-since < std::chrono::milliseconds(300)) return;
            event(@"pause_and_exposure_stable",s);
            click(panel,@"pt.pause");
            step = Step::Resumed;
            return;
        case Step::Resumed:
            if (!published || s.paused || s.spp <= baseline.spp) return;
            check(s.request == baseline.request, "resume reset generation");
            event(@"resumed_same_film",s);
            [window miniaturize:nil];
            step = Step::Minimizing;
            return;
        case Step::Minimizing:
            if (!window.miniaturized || s.inflight) return;
            baseline = s;
            since = now;
            step = Step::Hidden;
            return;
        case Step::Hidden:
            check(window.miniaturized && s.submissions == baseline.submissions && s.spp == baseline.spp,
                  "miniaturized window continued sampling");
            if (now-since < std::chrono::milliseconds(300)) return;
            event(@"miniaturized_submissions_stopped",s);
            [window deminiaturize:nil];
            [window makeKeyAndOrderFront:nil];
            step = Step::Restored;
            return;
        case Step::Restored: {
            if (window.miniaturized || !active || !published || s.submissions == baseline.submissions) return;
            event(@"restored_sampling",s);
            baseline = s;
            const auto size = window.contentView.bounds.size;
            [window setContentSize:NSMakeSize(size.width+41,size.height+29)];
            step = Step::Resized;
            return;
        }
        case Step::Resized:
            if (!active || !published || s.request == baseline.request || s.inflight_gpu_completed) return;
            check(s.width != baseline.width && s.height != baseline.height &&
                  s.width == int(view.drawableSize.width) && s.height == int(view.drawableSize.height),
                  "resized Film does not match drawable pixels");
            ticket = s;
            event(@"save_clicked_during_active_new_generation",s);
            click(panel,@"pt.save");
            step = Step::Saving;
            return;
        case Step::Saving:
            if (!fs::is_regular_file(dir/"lifecycle-save.json")) return;
            saved = verify_saved(dir,ticket,"lifecycle-save");
            event(@"verified_export_identity_and_linear_pixels",s);
            step = Step::SetOversize;
            return;
        case Step::SetOversize:
            if (!published || !active) return;
            ticket=s;
            since=now;
            // A small on-screen window requests 17,694,720 drawable pixels. The
            // production size gate must fire before acquiring a texture or Film.
            view.autoResizeDrawable=NO;
            view.drawableSize=CGSizeMake(5120,3456);
            step=Step::Oversized;
            return;
        case Step::Oversized:
            if (s.inflight) return;
            check(s.drawable_suspended && s.request==ticket.request && s.film_generation==ticket.film_generation &&
                  s.submissions==ticket.submissions && s.spp==ticket.inflight_spp &&
                  s.film_allocations==ticket.film_allocations && s.width==ticket.width && s.height==ticket.height,
                  "oversized drawable lost the previous Film, generation or sample boundary");
            if (now-since<std::chrono::milliseconds(250)) return;
            event(@"oversized_drawable_retained_film",s);
            save_name="retained-save.png";
            click(panel,@"pt.save");
            step=Step::SavingRetained;
            return;
        case Step::SavingRetained:
            if (!fs::is_regular_file(dir/"retained-save.json")) return;
            retained_save=verify_saved(dir,ticket,"retained-save");
            view.drawableSize=CGSizeMake(ticket.width,ticket.height);
            step=Step::RestoreSameFilm;
            return;
        case Step::RestoreSameFilm:
            if (s.drawable_suspended || !active || !published || s.spp<=ticket.inflight_spp) return;
            check(s.request==ticket.request && s.film_allocations==ticket.film_allocations,
                  "returning to previous size discarded the retained accumulation");
            event(@"same_size_resumed_without_generation_reset",s);
            ticket=s;
            // Hold the old GPU receipt while two legal native drawable sizes arrive.
            hold=true;
            view.drawableSize=CGSizeMake(s.width+8,s.height+2);
            step=Step::ReturnToPriorSize;
            return;
        case Step::ReturnToPriorSize:
            if (!s.inflight_gpu_completed) return;
            check(s.request>ticket.request && s.settings.width==ticket.width+8 && s.film_generation==ticket.film_generation,
                  "intermediate drawable failed to reach the request while old receipt was held");
            view.drawableSize=CGSizeMake(ticket.width,ticket.height);
            step=Step::AwaitCoalescedRequest;
            return;
        case Step::AwaitCoalescedRequest:
            check(s.request>=ticket.request+2 && s.settings.width==ticket.width && s.settings.height==ticket.height &&
                  s.film_allocations==ticket.film_allocations && s.inflight_gpu_completed,
                  "coalesced drawable did not return to the original size before allocation");
            event(@"coalesced_A_to_B_to_A_before_old_receipt_retired",s);
            fail_allocation=true;
            hold=false;
            step=Step::AllocationFailed;
            return;
        case Step::AllocationFailed:
            if (!s.drawable_suspended) return;
            check(!fail_allocation && !s.inflight && !s.live_films && s.request>ticket.request &&
                  s.film_allocations==ticket.film_allocations && s.submissions==ticket.submissions,
                  "failed replacement retained private resources or committed extra work");
            event(@"injected_new_film_allocation_failure",s);
            save_name="recovery-save.png";
            click(panel,@"pt.save");
            step=Step::SavingRecovery;
            return;
        case Step::SavingRecovery:
            if (!fs::is_regular_file(dir/"recovery-save.json")) return;
            allocation_recovery_save=verify_saved(dir,ticket,"recovery-save");
            view.drawableSize=CGSizeMake(ticket.width+4,ticket.height+10);
            step=Step::RestoreNewFilm;
            return;
        case Step::RestoreNewFilm:
            if (!active || !published) return;
            check(!s.drawable_suspended && s.request>ticket.request && s.film_allocations==ticket.film_allocations+1 &&
                  s.width==ticket.width+4 && s.height==ticket.height+10,
                  "valid replacement after allocation failure lost its native dimensions or generation");
            event(@"valid_new_aspect_ratio_published_after_allocation_failure",s);
            ticket=s;
            simulate_oom_after_generation=s.request;
            view.drawableSize=CGSizeMake(ticket.width+6,ticket.height+2);
            step=Step::CompletionFailure;
            return;
        case Step::CompletionFailure:
            if (!s.drawable_suspended) return;
            check(!simulate_oom_after_generation && !s.live_films && !s.inflight &&
                  s.film_allocations==ticket.film_allocations+1 && s.submissions==ticket.submissions+1 &&
                  s.published_generation==ticket.request && s.submissions==s.completions,
                  "failed first command was published or private Film survived completion OOM");
            event(@"simulated_completion_oom_after_first_resize_submission",s);
            save_name="completion-recovery.png";
            click(panel,@"pt.save");
            step=Step::SavingAfterCompletionFailure;
            return;
        case Step::SavingAfterCompletionFailure:
            if (!fs::is_regular_file(dir/"completion-recovery.json")) return;
            completion_recovery_save=verify_saved(dir,ticket,"completion-recovery");
            view.drawableSize=CGSizeMake(ticket.width+2,ticket.height+4);
            step=Step::RecoveredAfterCompletionFailure;
            return;
        case Step::RecoveredAfterCompletionFailure:
            if (!active || !published) return;
            check(s.width==ticket.width+2 && s.height==ticket.height+4 && s.request>ticket.request &&
                  s.film_allocations==ticket.film_allocations+2,"valid size did not restore sampling after completion OOM");
            event(@"resumed_after_simulated_completion_oom",s);
            step=Step::ReadyToClose;
            return;
        case Step::ReadyToClose:
            if (!active || s.inflight_gpu_completed) return;
            event(@"close_requested_with_trace_in_flight",s);
            baseline = s;
            step = Step::Closing;
            [window performClose:nil];
            return;
        case Step::Closing:
            return;
        }
    }
};

LifecycleChecks::LifecycleChecks(fs::path dir) : impl_(std::make_unique<Impl>(std::move(dir))) {}
LifecycleChecks::~LifecycleChecks() = default;
bool LifecycleChecks::hold_receipts() const { return impl_->hold; }
const char* LifecycleChecks::save_name() const { return impl_->save_name; }
bool LifecycleChecks::take_allocation_failure() {
    bool fail=impl_->fail_allocation;
    impl_->fail_allocation=false;
    return fail;
}
bool LifecycleChecks::simulate_completion_oom(std::uint64_t generation) {
    if (!impl_->simulate_oom_after_generation || generation<=impl_->simulate_oom_after_generation) return false;
    impl_->simulate_oom_after_generation=0;
    return true;
}
void LifecycleChecks::tick(NSWindow* window, MTKView* view, NSPanel* panel, const State& s) {
    try { impl_->tick(window,view,panel,s); }
    catch (const std::exception& e) {
        impl_->failure = e.what();
        impl_->event(@"failed",s);
        impl_->report(s,false);
        throw;
    }
}
void LifecycleChecks::finish(const State& s) {
    try {
        check(impl_->step == Impl::Step::Closing && impl_->saved, "window closed before save/close checks completed");
        check(s.submissions == impl_->baseline.submissions && s.completions == s.submissions &&
              !s.inflight && !s.live_films && !s.film_bytes, "close did not drain owned work and release Film");
        check(s.max_live_films==1 && s.max_inflight==1 && s.max_film_bytes <= impl_->max_pixels*PathFilm::bytes_per_pixel+16,
              "peak live Film storage/trace count exceeds observed drawable bound");
        impl_->event(@"closed_drained_released",s);
        impl_->report(s,true);
    } catch (const std::exception& e) {
        if (impl_->failure.empty()) impl_->failure=e.what();
        impl_->event(@"incomplete_teardown",s);
        impl_->report(s,false);
        throw;
    }
}
} // namespace pt::metal
