#pragma once

#import <Metal/Metal.h>

#include <array>
#include <cstddef>
#include <cstdint>
#include <string>
#include <type_traits>

namespace pt::metal {

// See ProbeInput and uint4[2] in mt0.metal. Use scalar storage on the host
// to make every uploaded byte and every array stride explicit.
struct alignas(16) ProbeInput {
    std::array<float, 4> position;
    std::uint32_t id;
    std::uint32_t flags;
    std::uint32_t tag;
    std::uint32_t reserved;
};
using ProbeWords = std::array<std::uint32_t, 8>;
struct alignas(16) ProbeOutput {
    ProbeWords words;
};
static_assert(std::is_standard_layout_v<ProbeInput> && std::is_trivially_copyable_v<ProbeInput>);
static_assert(sizeof(ProbeInput) == 32 && alignof(ProbeInput) == 16);
static_assert(offsetof(ProbeInput, position) == 0);
static_assert(offsetof(ProbeInput, id) == 16 && offsetof(ProbeInput, flags) == 20);
static_assert(offsetof(ProbeInput, tag) == 24 && offsetof(ProbeInput, reserved) == 28);
static_assert(sizeof(ProbeOutput) == 32 && alignof(ProbeOutput) == 16);
static_assert(offsetof(ProbeOutput, words) == 0);

struct Context {
    id<MTLDevice> device;
    id<MTLCommandQueue> queue;
    id<MTLLibrary> library;
    id<MTLComputePipelineState> pattern;
    std::string library_path;
};

Context open_context(const std::string& development_shader = {});
id<MTLComputePipelineState> compute_pipeline(const Context&, NSString* name);
void encode_pattern(const Context& context, id<MTLCommandBuffer> command,
                    id<MTLBuffer> film, std::uint32_t width, std::uint32_t height);

struct ProbeSample {
    std::uint32_t index;
    ProbeWords expected;
    ProbeWords actual;
};
struct ProbeResult {
    std::uint32_t active;
    std::uint32_t dispatched;
    std::uint32_t guard_records;
    std::array<ProbeSample, 3> samples;
};
ProbeResult run_probe(const Context& context);

} // namespace pt::metal
