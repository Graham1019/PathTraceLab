#pragma once
#include "pt/film.hpp"
#include "pt/transport.hpp"
#include <functional>
#include <memory>

namespace pt {
struct RenderSettings {
    std::string scene="cornell";
    int width=160,height=120,spp=16,threads=4,maxDepth=6;
    std::uint64_t seed=1;
    Integrator integrator=Integrator::Mis;
    Accel accel=Accel::Sah;
    double yaw=0,pitch=0,zoom=1;
    double galleryRoughness=0.27;
    int timeMs=0;
    bool reverseTiles=false;
};
Camera orbitCamera(Camera camera, const RenderSettings& settings);
struct Snapshot {
    std::uint64_t generation;
    Film film;
    int spp;
    double seconds, buildMs;
    std::size_t bvhBytes;
    PathStats stats;
    bool complete;
};
class Renderer {
    struct State;
    std::unique_ptr<State> state_;
public:
    // Optional observer runs immediately before publishing a fully accumulated pass.
    explicit Renderer(std::function<void(std::uint64_t,int)> beforePublish={});
    ~Renderer();
    std::uint64_t start(RenderSettings);
    void pause(bool);
    void cancel();
    std::shared_ptr<const Snapshot> snapshot() const;
    std::shared_ptr<const Snapshot> wait(std::uint64_t generation) const;
};
std::string metadata(const RenderSettings&,const Snapshot&,double exposure=0);
}
