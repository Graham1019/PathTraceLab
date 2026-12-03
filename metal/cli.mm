#include "probe.hpp"
#include "metal_profile.hpp"
#include "geometry_checks.hpp"
#include "film_checks.hpp"
#include "transport_checks.hpp"
#include "metal_output.hpp"
#include "pt/cli_options.hpp"
#include <chrono>
#include "pt_version.hpp"

#import <Foundation/Foundation.h>
#include <cstdio>
#include <exception>
#include <stdexcept>
#include <string>
#include <string_view>

namespace {
NSString* string_value(const char* value) {
    return [NSString stringWithUTF8String:value] ?: @"<invalid UTF-8>";
}

void print_json(NSDictionary* fields) {
    NSError* error = nil;
    NSData* data = [NSJSONSerialization dataWithJSONObject:fields options:NSJSONWritingSortedKeys error:&error];
    if (!data) throw std::runtime_error(error.localizedDescription.UTF8String ?: "cannot encode JSON");
    std::fwrite(data.bytes, 1, data.length, stdout);
    std::putchar('\n');
}

NSMutableDictionary* identity() {
    return [@{@"backend": @"metal", @"source_sha": string_value(PT_SHA),
              @"configuration": string_value(PT_CONFIG)} mutableCopy];
}

void device_info(NSMutableDictionary* fields, id<MTLDevice> device) {
    fields[@"device"] = device.name;
    fields[@"registry_id"] = @(device.registryID);
    fields[@"unified_memory"] = @(device.hasUnifiedMemory);
    fields[@"supports_raytracing"] = @(device.supportsRaytracing);
    fields[@"max_buffer_length"] = @(device.maxBufferLength);
    fields[@"os"] = NSProcessInfo.processInfo.operatingSystemVersionString;
    NSProcessInfo *info = NSProcessInfo.processInfo;
    switch (info.thermalState) {
        case NSProcessInfoThermalStateNominal: fields[@"thermal_state"]=@"nominal"; break;
        case NSProcessInfoThermalStateFair: fields[@"thermal_state"]=@"fair"; break;
        case NSProcessInfoThermalStateSerious: fields[@"thermal_state"]=@"serious"; break;
        case NSProcessInfoThermalStateCritical: fields[@"thermal_state"]=@"critical"; break;
        default: fields[@"thermal_state"]=@"unknown";
    }
    fields[@"physical_memory_bytes"]=@(info.physicalMemory);
    fields[@"logical_processors"]=@(info.activeProcessorCount);
}

NSArray* numbers(const pt::metal::ProbeWords& words) {
    NSMutableArray* values = [NSMutableArray arrayWithCapacity:words.size()];
    for (const auto word : words) [values addObject:@(word)];
    return values;
}

int cli(int argc, char** argv) {
    if (argc == 2 && std::string_view(argv[1]) == "--version") {
        std::printf("%s %s\n", PT_SHA, PT_CONFIG);
        return 0;
    }
    if (argc == 2 && std::string_view(argv[1]) == "--device") {
        auto fields = identity();
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        if (device) device_info(fields, device);
        fields[@"device_available"] = @(device != nil);
        print_json(fields);
        return device ? 0 : 77;
    }
    using Clock = std::chrono::steady_clock;
    const auto start = Clock::now();
    const auto ms = [](auto a, auto b) { return std::chrono::duration<double,std::milli>(b-a).count(); };
    std::string operation, development_shader, capture_path;
    bool display_probe = false, overwrite = false;
    pt::CliOptions options;
    uint32_t batch = 4;
    bool render_options = false, timings = false;
    for (int index = 1; index < argc; ++index) {
        const std::string_view arg = argv[index];
        if (arg == "--help") {
            std::puts("pt_metal_cli [--headless] --scene NAME --width W --height H --spp N --seed N "
                      "--integrator bsdf|nee|mis|albedo|normal|depth --accel brute|equal|sah --max-depth N --output image.png "
                      "[--overwrite] [--batch 1..16] [--timings] [--profile-display 0|1] [--capture NEW.gputrace]\n"
                      "Device tests: --probe | --geometry-check | --film-check | --transport-check [--development-shader PATH]");
            return 0;
        }
        if (arg == "--probe" || arg == "--geometry-check" || arg == "--film-check" || arg == "--transport-check") {
            if (!operation.empty()) throw std::invalid_argument("select one Metal operation");
            operation = arg;
        } else if (arg == "--overwrite") {
            render_options = true;
            overwrite = true;
        } else if (arg == "--headless" || arg == "--timings") {
            render_options = true;
            if (arg == "--timings") timings = true;
        } else {
            if (++index == argc) throw std::invalid_argument("missing value for " + std::string(arg));
            const std::string_view value = argv[index];
            if (arg == "--development-shader") {
                if (value.empty()) throw std::invalid_argument("empty shader path");
                development_shader = value;
            } else {
                render_options = true;
                if (arg == "--capture") capture_path = value;
                else if (arg == "--profile-display") display_probe = pt::cli_integer<int>(value,0,1) != 0;
                else if (arg == "--batch") batch = pt::cli_integer<uint32_t>(value,1,16);
                else pt::render_option(options, arg, value);
            }
        }
    }
    if (render_options && !operation.empty()) throw std::invalid_argument("render options require headless rendering");
    auto context = pt::metal::open_context(development_shader);
    if (operation == "--geometry-check") return geometry_checks(context);
    if (operation == "--film-check") return film_checks(context);
    if (operation == "--transport-check") return transport_checks(context);
    if (operation.empty()) {
        auto& settings = options.settings;
        pt::ExportPlan output(options.output);
        if (overwrite) output.authorizeOverwrite();
        pt::Scene scene;
        if (settings.scene == "pattern") {
            settings.spp = 1;
            scene.camera = {{0,0,2},{0,0,0},{0,1,0},45};
        } else {
            scene = pt::makeScene(settings.scene,settings.galleryRoughness);
            scene.camera = pt::orbitCamera(scene.camera,settings);
        }
        if (!capture_path.empty()) {
            auto fields = identity();
            [fields addEntriesFromDictionary:pt::metal::capture_frame(context,scene,settings,capture_path)];
            print_json(fields);
            return 0;
        }
        output.requireAuthorized();
        pt::metal::PathFilm film(context, scene, settings, 1);
        NSMutableArray* passes = timings ? [NSMutableArray array] : nil;
        const auto trace_start = Clock::now();
        while (film.submitted_spp() < static_cast<uint32_t>(settings.spp)) {
            @autoreleasepool {
                const auto count = std::min(batch, static_cast<uint32_t>(settings.spp) - film.submitted_spp());
                const auto first = film.submitted_spp();
                const auto result = film.run_batch(count);
                if (timings) [passes addObject:@{@"first_sample":@(first), @"batch":@(count),
                    @"cpu_encode_ms":@(result.cpu_encode_ms), @"cpu_submit_ms":@(result.cpu_submit_ms), @"gpu_trace_cb_ms":@(result.gpu_trace_ms),
                    @"trace_cb_encode_submit_wait_wall_ms":@(result.wall_ms)}];
            }
            if (settings.timeMs && ms(trace_start,Clock::now()) >= settings.timeMs) break;
        }
        const auto trace_end = Clock::now();
        auto frame = film.snapshot();
        auto fields = pt::metal::film_metadata(context,settings,frame,options.exposure);
        const auto setup = film.setup();
        fields[@"pack_bvh_ms"] = @(setup.pack_bvh_ms);
        fields[@"cpu_bvh_ms"] = @(setup.bvh_build_ms);
        fields[@"cpu_pack_ms"] = @(setup.pack_bvh_ms - setup.bvh_build_ms);
        if (display_probe) [fields addEntriesFromDictionary:pt::metal::profile_display(context,film,options.exposure)];
        fields[@"upload_ms"] = @(setup.upload_ms);
        fields[@"pipeline_ms"] = @(setup.pipeline_ms);
        fields[@"film_storage_bytes"] = @(film.storage_bytes());
        fields[@"allocation_ms"] = @(setup.allocation_ms);
        fields[@"clear_wall_ms"] = @(setup.clear_wall_ms);
        fields[@"trace_loop_wall_ms"] = @(ms(trace_start,trace_end));
        fields[@"batch"] = @(batch);
        if (timings) fields[@"passes"] = passes;
        const auto save_start = Clock::now();
        pt::metal::save_snapshot(frame, output, fields, options.exposure);
        fields[@"save_wall_ms"] = @(ms(save_start,Clock::now()));
        fields[@"cli_wall_ms"] = @(ms(start,Clock::now()));
        print_json(fields);
        return 0;
    }
    const auto result = pt::metal::run_probe(context);
    auto fields = identity();
    device_info(fields, context.device);
    NSMutableArray* samples = [NSMutableArray array];
    for (const auto& sample : result.samples)
        [samples addObject:@{@"index": @(sample.index), @"expected": numbers(sample.expected),
                              @"actual": numbers(sample.actual)}];
    fields[@"ok"] = @YES;
    fields[@"operation"] = @"abi_probe";
    fields[@"library"] = string_value(context.library_path.c_str());
    fields[@"shader_mode"] = development_shader.empty() ? @"metallib" : @"development_source";
    fields[@"active_records"] = @(result.active);
    fields[@"dispatched_threads"] = @(result.dispatched);
    fields[@"unchanged_guard_records"] = @(result.guard_records);
    fields[@"input_stride"] = @(sizeof(pt::metal::ProbeInput));
    fields[@"output_stride"] = @(sizeof(pt::metal::ProbeOutput));
    fields[@"representative_readbacks"] = samples;
    print_json(fields);
    return 0;
}
} // namespace

int main(int argc, char** argv) {
    @autoreleasepool {
        try {
            return cli(argc, argv);
        } catch (const std::exception& error) {
            auto fields = identity();
            fields[@"ok"] = @NO;
            fields[@"error"] = string_value(error.what());
            print_json(fields);
            return 1;
        }
    }
}
