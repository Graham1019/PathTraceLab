#pragma once
#include "pt/render.hpp"
#include <charconv>

namespace pt {
struct CliOptions {
    RenderSettings settings;
    double exposure = 0;
    std::filesystem::path output = "render.png";
};
template<class T> T cli_integer(std::string_view s,T lo,T hi) {
    T v{};
    auto [end,err]=std::from_chars(s.data(),s.data()+s.size(),v);
    if(err!=std::errc{}||end!=s.data()+s.size()||v<lo||v>hi) throw std::invalid_argument("invalid number: "+std::string(s));
    return v;
}

// Both headless backends interpret paired render options through this function.
inline void render_option(CliOptions& options, std::string_view key, std::string_view v) {
    auto& o = options.settings;
    if(key=="--width") o.width=cli_integer(v,1,16384);
    else if(key=="--height") o.height=cli_integer(v,1,16384);
    else if(key=="--yaw" || key=="--pitch" || key=="--zoom" || key=="--exposure") {
        std::size_t used=0;
        const double value=std::stod(std::string(v),&used);
        if(used!=v.size() || !std::isfinite(value) || (key=="--zoom" && value<=0) ||
           (key=="--exposure" && std::abs(value)>32))
            throw std::invalid_argument("invalid value for "+std::string(key));
        if(key=="--yaw") o.yaw=value;
        else if(key=="--pitch") o.pitch=value;
        else if(key=="--zoom") o.zoom=value;
        else options.exposure=value;
    }
    else if(key=="--gallery-roughness") {
        std::size_t used=0;
        o.galleryRoughness=std::stod(std::string(v),&used);
        if(used!=v.size() || !std::isfinite(o.galleryRoughness) || o.galleryRoughness<0 || o.galleryRoughness>1)
            throw std::invalid_argument("gallery roughness must be finite and in [0,1]");
    }
    else if(key=="--time-ms") o.timeMs=cli_integer(v,1,86400000);
    else if(key=="--spp") o.spp=cli_integer(v,1,10000000);
    else if(key=="--threads") o.threads=cli_integer(v,1,256);
    else if(key=="--max-depth") o.maxDepth=cli_integer(v,0,256);
    else if(key=="--seed") o.seed=cli_integer<std::uint64_t>(v,0,UINT64_MAX);
    else if(key=="--scene") o.scene=v;
    else if(key=="--accel") {
        if(v=="brute") o.accel=pt::Accel::Brute;
        else if(v=="equal") o.accel=pt::Accel::Equal;
        else if(v=="sah") o.accel=pt::Accel::Sah;
        else throw std::invalid_argument("unknown accelerator");
    }
    else if(key=="--integrator") {
        if(v=="bsdf") o.integrator=pt::Integrator::Bsdf;
        else if(v=="mis") o.integrator=pt::Integrator::Mis;
        else if(v=="nee") o.integrator=pt::Integrator::Nee;
        else if(v=="albedo") o.integrator=pt::Integrator::Albedo;
        else if(v=="normal") o.integrator=pt::Integrator::Normal;
        else if(v=="depth") o.integrator=pt::Integrator::Depth;
        else throw std::invalid_argument("unknown integrator");
    }
    else if(key=="--output") options.output=std::filesystem::path(std::u8string(v.begin(),v.end()));
    else throw std::invalid_argument("unknown option: "+std::string(key));
}
}
