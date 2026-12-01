#pragma once
#include "scene_gpu.hpp"

namespace pt::metal {
class FirstHitView {
public:
    FirstHitView(const Context&, const std::string& scene, std::string mode);
    void encode(id<MTLCommandBuffer>, id<MTLBuffer> film, uint32_t width, uint32_t height) const;
    void check_status() const;
    std::array<int, 4> reference(uint32_t x, uint32_t y, uint32_t width, uint32_t height) const;
    std::string scene_name, mode_name;
private:
    Scene scene_;
    GpuScene gpu_;
    id<MTLComputePipelineState> pipeline_;
    id<MTLBuffer> errors_;
    uint32_t mode_;
};
}
