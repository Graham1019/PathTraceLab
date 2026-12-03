#include "path_film.hpp"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstring>
#include <limits>
#include <stdexcept>

namespace pt::metal {
namespace {
using Clock = std::chrono::steady_clock;
using U32 = std::uint32_t;

double milliseconds(Clock::time_point start) {
    return std::chrono::duration<double, std::milli>(Clock::now() - start).count();
}

id<MTLBuffer> allocate(id<MTLDevice> device, std::size_t bytes, MTLResourceOptions storage, NSString* name) {
    if (bytes == 0 || bytes > device.maxBufferLength)
        throw std::length_error("GPU Film allocation exceeds device maximum buffer length");
    id<MTLBuffer> result = [device newBufferWithLength:bytes options:storage | MTLResourceHazardTrackingModeTracked];
    if (!result) throw std::runtime_error(std::string("cannot allocate ") + name.UTF8String);
    result.label = name;
    return result;
}

id<MTLCommandBuffer> command_buffer(id<MTLCommandQueue> queue, NSString* label) {
    id<MTLCommandBuffer> command = [queue commandBuffer];
    if (!command) throw std::runtime_error("cannot allocate GPU Film command buffer");
    command.label = label;
    return command;
}

void checked_completion(id<MTLCommandBuffer> command) {
    if (command.status != MTLCommandBufferStatusCompleted) {
        const char* detail = command.error.localizedDescription.UTF8String;
        throw std::runtime_error(std::string("Metal command did not complete: ") + (detail ? detail : "no diagnostic"));
    }
}

void check_encoding_queue(id<MTLCommandBuffer> command, id<MTLCommandQueue> expected) {
    if (!command || command.commandQueue != expected || !command.retainedReferences ||
        command.status > MTLCommandBufferStatusEnqueued)
        throw std::invalid_argument("Film requires a writable command buffer on its owning queue");
}

id<MTLBlitCommandEncoder> blit_encoder(id<MTLCommandBuffer> command, NSString* label) {
    id<MTLBlitCommandEncoder> encoder = [command blitCommandEncoder];
    if (!encoder) throw std::runtime_error("cannot create GPU Film blit encoder");
    encoder.label = label;
    return encoder;
}
MTLSize trace_group(id<MTLComputePipelineState> pipeline) {
    const NSUInteger x = std::min<NSUInteger>(16, pipeline.threadExecutionWidth);
    return MTLSizeMake(x,std::min<NSUInteger>(8,pipeline.maxTotalThreadsPerThreadgroup / x),1);
}

MTLSize trace_grid(int w, int h, MTLSize group) {
    return MTLSizeMake((w+group.width-1)/group.width,(h+group.height-1)/group.height,1);
}
} // namespace

NSDictionary* PathFilm::capture_state() const {
    auto buffers = [NSMutableArray array];
    id<MTLBuffer> bound[] = {scene_.info,scene_.primitives,scene_.nodes,scene_.indices,scene_.materials,
                              scene_.lights,sums_,counts_,nil,errors_};
    for (NSUInteger slot=0;slot<10;++slot) {
        if (slot==8) [buffers addObject:@{@"slot":@8,@"label":@"inline trace parameters",@"bytes":@(3*sizeof(PtU4))}];
        else [buffers addObject:@{@"slot":@(slot),@"label":bound[slot].label ?: @"",@"bytes":@(bound[slot].length)}];
    }
    auto group=trace_group(trace_);
    auto grid=trace_grid(width(),height(),group);
    return @{@"bindings":buffers,@"primitive_count":@(scene_.layout.counts.x),@"node_count":@(scene_.layout.counts.y),
             @"threads_per_group":@[@(group.width),@(group.height),@1],@"threadgroups":@[@(grid.width),@(grid.height),@1]};
}

PathFilm::PathFilm(const Context& context, const Scene& scene, const RenderSettings& settings, std::uint64_t generation)
    : context_(context), settings_(settings), generation_(generation) {
    const auto pixels = Film::checkedSize(width(), height());
    // Every valid Film must be exportable through its single staging buffer.
    const auto limit = context_.device.maxBufferLength;
    constexpr std::size_t counters = 4 * sizeof(U32);
    if (limit < counters || pixels > (limit - counters) / bytes_per_pixel)
        throw std::length_error("GPU Film snapshot exceeds device maximum buffer length");
    if (settings.maxDepth < 0 || settings.maxDepth > 256)
        throw std::invalid_argument("Metal maximum scattering depth must be in [0,256]");
    auto start = Clock::now();
    trace_ = compute_pipeline(context_, @"pt_trace_paths");
    setup_.pipeline_ms = milliseconds(start);
    start = Clock::now();
    const auto packed = pack_scene(scene, settings.accel == Accel::Equal ? Accel::Equal : Accel::Sah);
    setup_.pack_bvh_ms = milliseconds(start);
    setup_.bvh_build_ms = packed.bvh_build_ms;
    start = Clock::now();
    scene_ = upload_scene(context_, packed);
    setup_.upload_ms = milliseconds(start);
    start = Clock::now();
    sums_ = allocate(context_.device, pixels * sizeof(PtFilmSum), MTLResourceStorageModePrivate, @"Compensated linear HDR sums");
    counts_ = allocate(context_.device, pixels * sizeof(U32), MTLResourceStorageModePrivate, @"Per-pixel sample counts");
    errors_ = allocate(context_.device, 4 * sizeof(U32), MTLResourceStorageModePrivate, @"Path diagnostic counters");
    setup_.allocation_ms = milliseconds(start);

    start = Clock::now();
    id<MTLCommandBuffer> clear = command_buffer(context_.queue, @"Clear generation Film");
    auto blit = blit_encoder(clear, @"Clear sums, counts and errors");
    [blit fillBuffer:sums_ range:NSMakeRange(0, sums_.length) value:0];
    [blit fillBuffer:counts_ range:NSMakeRange(0, counts_.length) value:0];
    [blit fillBuffer:errors_ range:NSMakeRange(0, errors_.length) value:0];
    [blit endEncoding];
    [clear commit];
    [clear waitUntilCompleted];
    checked_completion(clear);
    setup_.clear_wall_ms = milliseconds(start);
}

void PathFilm::encode_trace(id<MTLCommandBuffer> command, U32 first_sample, U32 batch) {
    check_encoding_queue(command, context_.queue);
    if (first_sample != submitted_ || !batch || batch > max_batch)
        throw std::invalid_argument("GPU Film requires consecutive batches of 1 to 16 samples");
    if (batch > std::numeric_limits<U32>::max() - first_sample)
        throw std::overflow_error("GPU Film sample counter exhausted");
    if (last_trace_) {
        if (last_trace_.status < MTLCommandBufferStatusCompleted)
            throw std::logic_error("GPU Film already has one outstanding trace command");
        checked_completion(last_trace_);
    }
    id<MTLComputeCommandEncoder> encoder = [command computeCommandEncoder];
    if (!encoder) throw std::runtime_error("cannot create path tracing encoder");
    encoder.label = @"Software BVH path sampling";
    [encoder setComputePipelineState:trace_];
    bind_scene(encoder, scene_);
    [encoder setBuffer:sums_ offset:0 atIndex:6];
    [encoder setBuffer:counts_ offset:0 atIndex:7];
    const std::array<PtU4,3> params{{
        {static_cast<U32>(width()), static_cast<U32>(height()), first_sample, batch},
        {static_cast<U32>(settings_.seed), static_cast<U32>(settings_.seed >> 32),
         static_cast<U32>(settings_.maxDepth), static_cast<U32>(settings_.integrator)},
        {static_cast<U32>(settings_.accel), settings_.scene == "pattern" ? 1u : 0u, 0, 0}
    }};
    [encoder setBytes:params.data() length:sizeof(params) atIndex:8];
    [encoder setBuffer:errors_ offset:0 atIndex:9];
    const auto group = trace_group(trace_);
    [encoder dispatchThreadgroups:trace_grid(width(),height(),group) threadsPerThreadgroup:group];
    [encoder endEncoding];
    submitted_ = first_sample + batch;
    last_trace_ = command;
}

void PathFilm::discard_uncommitted_trace(id<MTLCommandBuffer> command, U32 first_sample) {
    if (command && command==last_trace_ && command.status<MTLCommandBufferStatusCommitted) {
        submitted_=first_sample;
        last_trace_=nil;
    }
}

TraceTiming PathFilm::run_batch(U32 batch) {
    const auto start = Clock::now();
    auto command = command_buffer(context_.queue, @"Isolated path trace batch");
    encode_trace(command, submitted_, batch);
    TraceTiming timing;
    timing.cpu_encode_ms = milliseconds(start);
    const auto submit_start = Clock::now();
    [command commit];
    timing.cpu_submit_ms = milliseconds(submit_start);
    [command waitUntilCompleted];
    checked_completion(command);
    timing.wall_ms = milliseconds(start);
    const double begin = command.GPUStartTime, end = command.GPUEndTime;
    if (std::isfinite(begin) && std::isfinite(end) && begin > 0 && end > begin)
        timing.gpu_trace_ms = 1000.0 * (end - begin);
    return timing;
}

void PathFilm::encode_display(id<MTLRenderCommandEncoder> encoder, double exposure) const {
    if (!encoder || !std::isfinite(exposure) || std::abs(exposure) > 32)
        throw std::invalid_argument("invalid GPU Film display encoder or exposure");
    const std::array<U32,2> dimensions{static_cast<U32>(width()), static_cast<U32>(height())};
    const float ev = static_cast<float>(exposure);
    [encoder setFragmentBuffer:sums_ offset:0 atIndex:0];
    [encoder setFragmentBuffer:counts_ offset:0 atIndex:1];
    [encoder setFragmentBytes:dimensions.data() length:sizeof(dimensions) atIndex:2];
    [encoder setFragmentBytes:&ev length:sizeof(ev) atIndex:3];
}

id<MTLBuffer> PathFilm::encode_error_status(id<MTLCommandBuffer> command) const {
    check_encoding_queue(command, context_.queue);
    auto status = allocate(context_.device, errors_.length, MTLResourceStorageModeShared, @"Path status readback");
    auto blit = blit_encoder(command, @"Copy four path counters");
    [blit copyFromBuffer:errors_ sourceOffset:0 toBuffer:status destinationOffset:0 size:errors_.length];
    [blit endEncoding];
    return status;
}

PathSnapshot PathFilm::snapshot(bool keep_raw) {
    if (last_trace_ && last_trace_.status < MTLCommandBufferStatusCommitted)
        throw std::logic_error("commit the pending trace before requesting an ordered Film snapshot");
    const auto start = Clock::now();
    // A new staging allocation per request freezes the boundary. No active Film
    // resource is mapped, and later traces cannot write this snapshot's bytes.
    const auto sum_bytes = sums_.length, count_bytes = counts_.length;
    auto staging = allocate(context_.device, sum_bytes + count_bytes + errors_.length,
                            MTLResourceStorageModeShared, @"Immutable Film snapshot");
    auto command = command_buffer(context_.queue, @"Film snapshot readback");
    auto blit = blit_encoder(command, @"Read sums, per-pixel counts and diagnostics");
    [blit copyFromBuffer:sums_ sourceOffset:0 toBuffer:staging destinationOffset:0 size:sum_bytes];
    [blit copyFromBuffer:counts_ sourceOffset:0 toBuffer:staging destinationOffset:sum_bytes size:count_bytes];
    [blit copyFromBuffer:errors_ sourceOffset:0 toBuffer:staging destinationOffset:sum_bytes + count_bytes size:errors_.length];
    [blit endEncoding];
    [command commit];
    [command waitUntilCompleted];
    checked_completion(command);
    if (last_trace_) checked_completion(last_trace_);
    const auto read_ms = milliseconds(start);
    const auto resolve_start = Clock::now();
    PathSnapshot result{Film(width(), height()), generation_, submitted_, {}, read_ms, 0, {}, {}};
    const auto* bytes = static_cast<const std::byte*>(staging.contents);
    std::memcpy(result.errors.data(), bytes + sum_bytes + count_bytes, sizeof(result.errors));
    for (std::size_t i = 0; i < result.errors.size(); ++i)
        if (result.errors[i] != 0)
            throw std::runtime_error("GPU path diagnostic counter " + std::to_string(i) + " = " + std::to_string(result.errors[i]));
    if (keep_raw) {
        result.raw_sums.resize(sum_bytes / sizeof(PtFilmSum));
        result.raw_counts.resize(count_bytes / sizeof(U32));
        std::memcpy(result.raw_sums.data(), bytes, sum_bytes);
        std::memcpy(result.raw_counts.data(), bytes + sum_bytes, count_bytes);
    }
    for (int y = 0; y < height(); ++y) {
        for (int x = 0; x < width(); ++x) {
            const auto i = static_cast<std::size_t>(y) * width() + x;
            PtFilmSum sum;
            U32 count;
            std::memcpy(&sum, bytes + i * sizeof(sum), sizeof(sum));
            std::memcpy(&count, bytes + sum_bytes + i * sizeof(count), sizeof(count));
            if (count != submitted_)
                throw std::runtime_error("GPU Film pixel " + std::to_string(i) + " has count " +
                    std::to_string(count) + ", expected " + std::to_string(submitted_));
            const Vec3 linear_sum{sum.high.x, sum.high.y, sum.high.z};
            if (!finite(linear_sum))
                throw std::runtime_error("nonfinite GPU Film pixel " + std::to_string(i));
            if (count) result.film.add(x, y, linear_sum / count);
        }
    }
    result.resolve_cpu_ms = milliseconds(resolve_start);
    return result;
}
} // namespace pt::metal
