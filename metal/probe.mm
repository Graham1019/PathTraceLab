#include "probe.hpp"

#import <Foundation/Foundation.h>
#include <mach-o/dyld.h>

#include <algorithm>
#include <bit>
#include <cstring>
#include <filesystem>
#include <limits>
#include <stdexcept>
#include <vector>

namespace pt::metal {
namespace {
namespace fs = std::filesystem;

std::runtime_error metal_error(const std::string& operation, NSError* error) {
    const char* detail = error.localizedDescription.UTF8String;
    return std::runtime_error(operation + ": " + (detail ? detail : "no diagnostic from Metal"));
}

fs::path executable_directory() {
    std::uint32_t size = 0;
    _NSGetExecutablePath(nullptr, &size);
    std::vector<char> buffer(size);
    if (!size || _NSGetExecutablePath(buffer.data(), &size) != 0)
        throw std::runtime_error("cannot resolve executable path");
    return fs::canonical(buffer.data()).parent_path();
}

fs::path packaged_library() {
    const fs::path bin = executable_directory();
    for (const fs::path& path : {bin / "pt.metallib",
                                 bin.parent_path() / "share" / "pathtracelab" / "pt.metallib"}) {
        if (fs::is_regular_file(path)) return path;
    }
    throw std::runtime_error("pt.metallib missing beside executable or in ../share/pathtracelab");
}

} // namespace

id<MTLComputePipelineState> compute_pipeline(const Context& context, NSString* name) {
    id<MTLFunction> function = [context.library newFunctionWithName:name];
    if (!function) throw std::runtime_error(std::string("missing Metal entry point: ") + name.UTF8String);
    NSError* error = nil;
    id<MTLComputePipelineState> pipeline =
        [context.device newComputePipelineStateWithFunction:function error:&error];
    if (!pipeline) throw metal_error(name.UTF8String, error);
    return pipeline;
}

namespace {
constexpr std::uint32_t probe_active = 67;
constexpr std::uint32_t probe_group = 32;
constexpr std::uint32_t probe_dispatched = ((probe_active + probe_group - 1) / probe_group) * probe_group;
constexpr std::uint32_t guard_word = 0xada5beefu;

ProbeInput make_input(std::uint32_t i) {
    const float index = static_cast<float>(i);
    return {{index + 0.25f, -index - 0.5f, index * 2.0f, 128.0f - index},
            i + 4001u, 0x80000000u | i, 0xabc00000u + i, ~i};
}

ProbeWords expected_probe(const ProbeInput& v) {
    return {std::bit_cast<std::uint32_t>(v.position[2]), std::bit_cast<std::uint32_t>(v.position[0]),
            std::bit_cast<std::uint32_t>(v.position[1]), std::bit_cast<std::uint32_t>(v.position[3]),
            v.flags, v.tag, v.reserved, v.id};
}
} // namespace

Context open_context(const std::string& development_shader) {
    Context context{};
    context.device = MTLCreateSystemDefaultDevice();
    if (!context.device) throw std::runtime_error("no default Metal device");
    context.queue = [context.device newCommandQueue];
    if (!context.queue) throw std::runtime_error("could not create Metal command queue");

    const bool development = !development_shader.empty();
    const auto path = development ? fs::canonical(development_shader) : packaged_library();
    context.library_path = path.string();
    NSURL* url = [NSURL fileURLWithFileSystemRepresentation:path.c_str() isDirectory:NO relativeToURL:nil];
    NSError* error = nil;
    if (development) {
        NSString* source = [NSString stringWithContentsOfURL:url encoding:NSUTF8StringEncoding error:&error];
        if (!source) throw metal_error("read development shader", error);
        MTLCompileOptions* options = [MTLCompileOptions new];
        options.languageVersion = MTLLanguageVersion2_4;
        options.mathMode = MTLMathModeSafe;
        context.library = [context.device newLibraryWithSource:source options:options error:&error];
    } else {
        context.library = [context.device newLibraryWithURL:url error:&error];
    }
    if (!context.library) throw metal_error("load " + context.library_path, error);
    context.pattern = compute_pipeline(context, @"pt_pattern");
    return context;
}

void encode_pattern(const Context& context, id<MTLCommandBuffer> command,
                    id<MTLBuffer> film, std::uint32_t width, std::uint32_t height) {
    const auto pixels = static_cast<std::uint64_t>(width) * height;
    if (!command || !film || !pixels || pixels > std::numeric_limits<std::uint32_t>::max() ||
        pixels > film.length / (sizeof(float) * 4))
        throw std::runtime_error("invalid pattern command, Film dimensions or buffer capacity");
    id<MTLComputeCommandEncoder> encoder = [command computeCommandEncoder];
    if (!encoder) throw std::runtime_error("cannot create pattern compute encoder");
    encoder.label = @"MT0 gradient and checker";
    [encoder setComputePipelineState:context.pattern];
    [encoder setBuffer:film offset:0 atIndex:0];
    const std::array<std::uint32_t, 2> size{width, height};
    [encoder setBytes:size.data() length:sizeof(size) atIndex:1];
    const NSUInteger group_x = std::min<NSUInteger>(16, context.pattern.threadExecutionWidth);
    const NSUInteger group_y = std::min<NSUInteger>(8, context.pattern.maxTotalThreadsPerThreadgroup / group_x);
    [encoder dispatchThreadgroups:MTLSizeMake((width + static_cast<NSUInteger>(group_x) - 1) / group_x,
                                              (height + static_cast<NSUInteger>(group_y) - 1) / group_y, 1)
            threadsPerThreadgroup:MTLSizeMake(group_x, group_y, 1)];
    [encoder endEncoding];
}

ProbeResult run_probe(const Context& context) {
    std::array<ProbeInput, probe_dispatched> inputs{};
    std::array<ProbeOutput, probe_dispatched> outputs{};
    for (std::uint32_t i = 0; i < probe_dispatched; ++i) {
        inputs[i] = make_input(i);
        outputs[i].words.fill(guard_word);
    }
    id<MTLBuffer> input = [context.device newBufferWithBytes:inputs.data() length:sizeof(inputs)
                                                       options:MTLResourceStorageModeShared];
    id<MTLBuffer> output = [context.device newBufferWithBytes:outputs.data() length:sizeof(outputs)
                                                        options:MTLResourceStorageModeShared];
    if (!input || !output) throw std::runtime_error("cannot allocate ABI probe buffers");
    input.label = @"MT0 ABI inputs";
    output.label = @"MT0 ABI outputs and tail canaries";
    auto pipeline = compute_pipeline(context, @"pt_probe");
    if (pipeline.maxTotalThreadsPerThreadgroup < probe_group)
        throw std::runtime_error("device cannot execute 32-thread probe group");
    id<MTLCommandBuffer> command = [context.queue commandBuffer];
    id<MTLComputeCommandEncoder> encoder = [command computeCommandEncoder];
    if (!encoder) throw std::runtime_error("cannot encode ABI probe");
    command.label = @"MT0 ABI round-trip";
    encoder.label = @"MT0 typed record read and write";
    [encoder setComputePipelineState:pipeline];
    [encoder setBuffer:input offset:0 atIndex:0];
    [encoder setBuffer:output offset:0 atIndex:1];
    [encoder setBytes:&probe_active length:sizeof(probe_active) atIndex:2];
    [encoder dispatchThreadgroups:MTLSizeMake(probe_dispatched / probe_group, 1, 1)
            threadsPerThreadgroup:MTLSizeMake(probe_group, 1, 1)];
    [encoder endEncoding];
    [command commit];
    [command waitUntilCompleted];
    if (command.status != MTLCommandBufferStatusCompleted)
        throw metal_error("ABI probe command buffer", command.error);
    std::memcpy(outputs.data(), output.contents, sizeof(outputs));

    ProbeWords canary;
    canary.fill(guard_word);
    ProbeResult result{probe_active, probe_dispatched, probe_dispatched - probe_active, {}};
    for (std::uint32_t i = 0; i < probe_dispatched; ++i) {
        const auto expected = i < probe_active ? expected_probe(inputs[i]) : canary;
        for (std::size_t word = 0; word < expected.size(); ++word) {
            if (outputs[i].words[word] != expected[word])
                throw std::runtime_error("ABI readback mismatch at record " + std::to_string(i) +
                    " word " + std::to_string(word) + " expected " + std::to_string(expected[word]) +
                    " actual " + std::to_string(outputs[i].words[word]));
        }
    }
    const std::array<std::uint32_t, 3> indices{0, probe_active / 2, probe_active - 1};
    for (std::size_t s = 0; s < indices.size(); ++s) {
        const auto i = indices[s];
        result.samples[s] = {i, expected_probe(inputs[i]), outputs[i].words};
    }
    return result;
}
} // namespace pt::metal
