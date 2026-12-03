#include "pt/film.hpp"
#include "pt_version.hpp"
#include "pt/render.hpp"
#include <charconv>
#include <iostream>
#include <sstream>
#include <string_view>
namespace {
struct Options {
    pt::RenderSettings settings;
    std::filesystem::path output="render.png";
};
template<class T> T integer(std::string_view s,T lo,T hi) {
    T v{};
    auto [end,err]=std::from_chars(s.data(),s.data()+s.size(),v);
    if(err!=std::errc{}||end!=s.data()+s.size()||v<lo||v>hi) throw std::invalid_argument("invalid number: "+std::string(s));
    return v;
}
void help() {
    std::cout<<"pt_cli [--headless] --scene pattern|cornell|gallery|lab --width W --height H --spp N --seed N\n"
               "       --integrator bsdf|nee|mis|normal|albedo|depth --accel brute|equal|sah --gallery-roughness R --time-ms MS --threads N --max-depth N --output name.png|name.pfm\n"
               "Creates sibling PNG, linear PFM and JSON. Use --overwrite to replace inspected existing files. Use --version for build identity.\n";
}
}
int run(int argc,char** argv) try {
    Options options;
    auto& o=options.settings;
    bool overwrite=false;
    for(int i=1;i<argc;++i) {
        std::string_view key=argv[i];
        if(key=="--help") { help(); return 0; }
        if(key=="--version") { std::cout<<PT_SHA<<" "<<PT_CONFIG<<"\n"; return 0; }
        if(key=="--headless") continue;
        if(key=="--overwrite") { overwrite=true; continue; }
        if(i+1>=argc) throw std::invalid_argument("missing value for "+std::string(key));
        std::string_view v=argv[++i];
        if(key=="--width") o.width=integer(v,1,16384);
        else if(key=="--height") o.height=integer(v,1,16384);
        else if(key=="--gallery-roughness") {
            std::size_t used=0;
            o.galleryRoughness=std::stod(std::string(v),&used);
            if(used!=v.size() || !std::isfinite(o.galleryRoughness) || o.galleryRoughness<0 || o.galleryRoughness>1)
                throw std::invalid_argument("gallery roughness must be finite and in [0,1]");
        }
        else if(key=="--time-ms") o.timeMs=integer(v,1,86400000);
        else if(key=="--spp") o.spp=integer(v,1,10000000);
        else if(key=="--threads") o.threads=integer(v,1,256);
        else if(key=="--max-depth") o.maxDepth=integer(v,0,256);
        else if(key=="--seed") o.seed=integer<std::uint64_t>(v,0,UINT64_MAX);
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
    pt::Film::checkedSize(o.width,o.height);
    pt::ExportPlan output(options.output);
    if(overwrite) output.authorizeOverwrite();
    output.requireAuthorized();
    if(o.scene=="pattern") {
        auto film=pt::Film::testPattern(o.width,o.height);
        std::ostringstream info;
        info<<"{\"scene\":\"pattern\",\"spp\":1,\"width\":"<<o.width<<",\"height\":"<<o.height
            <<",\"source_sha\":\""<<PT_SHA<<"\",\"configuration\":\""<<PT_CONFIG<<"\"}";
        pt::saveFilm(film,output,info.str());
        std::cout<<info.str()<<'\n';
    } else {
        pt::Renderer renderer;
        auto frame=renderer.wait(renderer.start(o));
        auto info=pt::metadata(o,*frame);
        pt::saveFilm(frame->film,output,info);
        std::cout<<info<<'\n';
    }
    return 0;
} catch(const std::exception& e) { std::cerr<<"pt_cli: "<<e.what()<<'\n'; return 1; }

#ifdef _WIN32
int wmain(int argc,wchar_t** argv) {
    std::vector<std::string> args;
    std::vector<char*> pointers;
    for(int i=0;i<argc;++i) {
        auto bytes=std::filesystem::path(argv[i]).u8string();
        args.emplace_back(bytes.begin(),bytes.end());
    }
    for(auto& arg:args) pointers.push_back(arg.data());
    return run(argc,pointers.data());
}
#else
int main(int argc,char** argv) { return run(argc,argv); }
#endif
