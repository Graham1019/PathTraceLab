#include "pt/cli_options.hpp"
#include "pt_version.hpp"
#include "pt/render.hpp"
#include <charconv>
#include <iostream>
#include <sstream>
#include <string_view>
namespace {
void help() {
    std::cout<<"pt_cli [--headless] --scene pattern|cornell|gallery|lab --width W --height H --spp N --seed N\n"
               "       --integrator bsdf|nee|mis|normal|albedo|depth --accel brute|equal|sah --gallery-roughness R --time-ms MS --threads N --max-depth N --yaw R --pitch R --zoom Z --exposure EV --output name.png|name.pfm\n"
               "Creates sibling PNG, linear PFM and JSON. Use --overwrite to replace inspected existing files. Use --version for build identity.\n";
}
}
int run(int argc,char** argv) try {
    pt::CliOptions options;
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
        pt::render_option(options, key, v);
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
        pt::saveFilm(film,output,info.str(),options.exposure);
        std::cout<<info.str()<<'\n';
    } else {
        pt::Renderer renderer;
        auto frame=renderer.wait(renderer.start(o));
        auto info=pt::metadata(o,*frame,options.exposure);
        pt::saveFilm(frame->film,output,info,options.exposure);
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
