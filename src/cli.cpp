#include "pt/film.hpp"
#include "pt_version.hpp"
#include "pt/transport.hpp"
#include <charconv>
#include <iostream>
#include <sstream>
#include <string_view>
namespace {
struct Options {
    int width=160,height=120,spp=8,threads=1,depth=6;
    std::uint64_t seed=1;
    std::string scene="cornell";
    pt::Accel accel=pt::Accel::Sah;
    pt::Integrator integrator=pt::Integrator::Mis;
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
               "       --integrator bsdf|nee|mis|normal|albedo|depth --accel brute|equal|sah --threads N --max-depth N --output name.png|name.pfm\n"
               "Writes sibling PNG, linear PFM and JSON files. Use --version for build identity.\n";
}
}
int main(int argc,char** argv) try {
    Options o;
    for(int i=1;i<argc;++i) {
        std::string_view key=argv[i];
        if(key=="--help") { help(); return 0; }
        if(key=="--version") { std::cout<<PT_SHA<<" "<<PT_CONFIG<<"\n"; return 0; }
        if(key=="--headless") continue;
        if(i+1>=argc) throw std::invalid_argument("missing value for "+std::string(key));
        std::string_view v=argv[++i];
        if(key=="--width") o.width=integer(v,1,16384);
        else if(key=="--height") o.height=integer(v,1,16384);
        else if(key=="--spp") o.spp=integer(v,1,10000000);
        else if(key=="--threads") o.threads=integer(v,1,256);
        else if(key=="--max-depth") o.depth=integer(v,0,256);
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
        else if(key=="--output") o.output=std::filesystem::u8path(v);
        else throw std::invalid_argument("unknown option: "+std::string(key));
    }
    pt::Film::checkedSize(o.width,o.height);
    pt::validateOutput(o.output);
    pt::Film film(o.width,o.height);
    pt::PathStats stats;
    if(o.scene=="pattern") film=pt::Film::testPattern(o.width,o.height);
    else {
        auto scene=pt::makeScene(o.scene);
        pt::Intersector accel(scene.primitives,o.accel);
        for(int y=0;y<o.height;++y) for(int x=0;x<o.width;++x) {
            const std::uint64_t pixel=std::uint64_t(y)*o.width+x;
            for(int i=0;i<o.spp;++i) {
                auto ray=scene.camera.ray((x+pt::sample1D(pixel,i,0,o.seed))/o.width,
                    (y+pt::sample1D(pixel,i,1,o.seed))/o.height,double(o.width)/o.height);
                film.add(x,y,pt::radiance(scene,&accel,ray,pixel,i,o.seed,o.depth,o.integrator,stats));
            }
        }
    }
    std::ostringstream json;
    json<<"{\"scene\":\""<<o.scene<<"\",\"spp\":"<<(o.scene=="pattern"?1:o.spp)<<",\"width\":"<<o.width<<",\"height\":"<<o.height
        <<",\"source_sha\":\""<<PT_SHA<<"\",\"configuration\":\""<<PT_CONFIG<<"\"}";
    pt::saveFilm(film,o.output,json.str());
    std::cout<<json.str()<<'\n';
    return 0;
} catch(const std::exception& e) { std::cerr<<"pt_cli: "<<e.what()<<'\n'; return 1; }
