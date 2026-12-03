#pragma once

#include "scene_gpu.hpp"
#include "pt/render.hpp"

namespace pt::metal {

struct FilmSetupTiming {
    double pipeline_ms{}, pack_bvh_ms{}, bvh_build_ms{}, upload_ms{}, allocation_ms{}, clear_wall_ms{};
};
struct TraceTiming {
    double cpu_encode_ms{}, cpu_submit_ms{}, gpu_trace_ms{-1}, wall_ms{};
};
struct PathSnapshot {
    Film film; // Resolved CPU output: one linear mean per pixel; spp is the GPU sample count.
    std::uint64_t generation;
    std::uint32_t spp;
    std::array<std::uint32_t, 4> errors;
    double readback_ms{}, resolve_cpu_ms{};
    // Populated only by explicit diagnostic readback with keep_raw=true.
    std::vector<PtFilmSum> raw_sums;
    std::vector<std::uint32_t> raw_counts;
};

// One owner per generation; caller supplies its final camera in scene.camera.
// Encode, submit and snapshot on one serial owner thread. A caller-managed trace
// command must be committed on the context queue before requesting a snapshot.
class PathFilm {
public:
    static constexpr std::uint32_t max_batch = 16;
    static constexpr std::size_t bytes_per_pixel = sizeof(PtFilmSum) + sizeof(std::uint32_t);
    PathFilm(const Context&, const Scene&, const RenderSettings&, std::uint64_t generation);
    PathFilm(const PathFilm&) = delete;
    PathFilm& operator=(const PathFilm&) = delete;

    void encode_trace(id<MTLCommandBuffer>, std::uint32_t first_sample, std::uint32_t batch);
    // Called only when viewer encoding fails before the command was committed.
    void discard_uncommitted_trace(id<MTLCommandBuffer>, std::uint32_t first_sample);
    TraceTiming run_batch(std::uint32_t batch);
    void encode_display(id<MTLRenderCommandEncoder>, double exposure) const;
    // Returned per-command status becomes CPU-readable after command completion.
    id<MTLBuffer> encode_error_status(id<MTLCommandBuffer>) const;
    PathSnapshot snapshot(bool keep_raw = false);
    NSDictionary* capture_state() const;

    std::uint32_t submitted_spp() const { return submitted_; }
    std::uint64_t generation() const { return generation_; }
    int width() const { return settings_.width; }
    int height() const { return settings_.height; }
    std::size_t storage_bytes() const { return sums_.length + counts_.length + errors_.length; }
    const FilmSetupTiming& setup() const { return setup_; }

private:
    Context context_;
    RenderSettings settings_;
    std::uint64_t generation_{};
    std::uint32_t submitted_{};
    GpuScene scene_{};
    id<MTLComputePipelineState> trace_;
    id<MTLBuffer> sums_, counts_, errors_;
    id<MTLCommandBuffer> last_trace_;
    FilmSetupTiming setup_;
};
} // namespace pt::metal
