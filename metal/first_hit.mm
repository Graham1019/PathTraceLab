#include "first_hit.hpp"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <limits>
#include <stdexcept>

namespace pt::metal {
FirstHitView::FirstHitView(const Context& context, const std::string& scene, std::string mode)
    : scene_name(scene), mode_name(std::move(mode)), scene_(makeScene(scene_name)),
      gpu_(upload_scene(context, pack_scene(scene_))), pipeline_(compute_pipeline(context, @"pt_first_hit")) {
    constexpr std::array<std::string_view, 5> modes{"normal", "id", "depth", "face", "material"};
    const auto found = std::find(modes.begin(), modes.end(), mode_name);
    if (found == modes.end()) throw std::invalid_argument("unknown first-hit view: " + mode_name);
    mode_ = static_cast<uint32_t>(found - modes.begin());
    errors_ = [context.device newBufferWithLength:3 * sizeof(uint32_t) options:MTLResourceStorageModeShared];
    if (!errors_) throw std::runtime_error("cannot allocate first-hit status");
    std::memset(errors_.contents, 0, errors_.length);
}

void FirstHitView::encode(id<MTLCommandBuffer> command, id<MTLBuffer> film,
                          uint32_t width, uint32_t height) const {
    const std::array<uint32_t,4> params{width, height, 1, mode_};
    auto encoder = [command computeCommandEncoder];
    if (!encoder) throw std::runtime_error("cannot encode first-hit view");
    encoder.label = @"MT1 closest-hit diagnostic";
    [encoder setComputePipelineState:pipeline_];
    bind_scene(encoder, gpu_);
    [encoder setBuffer:film offset:0 atIndex:6];
    [encoder setBytes:params.data() length:sizeof(params) atIndex:7];
    [encoder setBuffer:errors_ offset:0 atIndex:8];
    [encoder dispatchThreads:MTLSizeMake(width,height,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
    [encoder endEncoding];
}

void FirstHitView::check_status() const {
    const auto errors = static_cast<const uint32_t*>(errors_.contents);
    if (errors[0] || errors[1] || errors[2]) throw std::runtime_error("invalid GPU first-hit traversal");
}

std::array<int,4> FirstHitView::reference(uint32_t x, uint32_t y, uint32_t width, uint32_t height) const {
    const auto ray = scene_.camera.ray((x + 0.5) / width, (y + 0.5) / height, double(width) / height);
    Hit hit{};
    TraceStats stats{};
    if (!bruteClosest(scene_.primitives, ray, 0, std::numeric_limits<double>::infinity(), hit, stats))
        return {0,0,0,255};
    const auto unorm = [](double v) { return int(std::lround(255 * std::clamp(v,0.0,1.0))); };
    if (mode_ == 0)
        return {unorm((hit.normal.x + 1)/2), unorm((hit.normal.y + 1)/2), unorm((hit.normal.z + 1)/2),255};
    if (mode_ == 1 || mode_ == 4) {
        const uint32_t id = static_cast<uint32_t>(mode_ == 1 ? hit.primitive : hit.material) + 1;
        return {int(id*97 & 255),int(id*57 & 255),int(id*23 & 255),255};
    }
    const int gray = mode_ == 2 ? unorm(hit.t / (1 + hit.t)) : (hit.frontFace ? 255 : 0);
    return {gray,gray,gray,255};
}
}
