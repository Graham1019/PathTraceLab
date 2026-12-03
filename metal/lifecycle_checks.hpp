#pragma once
#import <AppKit/AppKit.h>
#import <MetalKit/MetalKit.h>
#include "pt/render.hpp"
#include <filesystem>
#include <memory>

namespace pt::metal {
struct LifecycleState {
    std::uint64_t request{}, film_generation{}, published_generation{}, inflight_generation{};
    std::uint64_t submissions{}, completions{}, stale_drops{}, film_allocations{};
    std::uint64_t live_films{}, max_live_films{}, inflight{}, max_inflight{}, film_bytes{}, max_film_bytes{};
    std::uint32_t spp{}, inflight_spp{};
    int width{}, height{};
    RenderSettings settings;
    double exposure{};
    bool paused{}, inflight_gpu_completed{}, drawable_suspended{};
};

class LifecycleChecks {
public:
    explicit LifecycleChecks(std::filesystem::path dir);
    ~LifecycleChecks();
    bool hold_receipts() const;
    bool take_allocation_failure();
    bool simulate_completion_oom(std::uint64_t generation);
    const char* save_name() const;
    void tick(NSWindow*, MTKView*, NSPanel*, const LifecycleState&);
    void finish(const LifecycleState& after_drain);
private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
};
} // namespace pt::metal
