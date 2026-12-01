#include "probe.hpp"
#include "geometry_checks.hpp"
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
    std::string operation;
    std::string development_shader;
    for (int index = 1; index < argc; ++index) {
        const std::string_view arg = argv[index];
        if ((arg == "--probe" || arg == "--geometry-check") && operation.empty()) {
            operation = arg;
        } else if (arg == "--development-shader" && development_shader.empty() && index + 1 < argc) {
            development_shader = argv[++index];
            if (development_shader.empty()) throw std::runtime_error("empty development shader path");
        } else {
            throw std::runtime_error("usage: pt_metal_cli --device | --version | (--probe | --geometry-check) [--development-shader PATH]");
        }
    }
    if (operation.empty()) throw std::runtime_error("select --version, --device, --geometry-check or --probe");
    auto context = pt::metal::open_context(development_shader);
    if (operation == "--geometry-check") return geometry_checks(context);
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
