#include "pt/film.hpp"
#include <array>
#include <chrono>
#include <filesystem>
#include <fstream>
#include <future>
#include <iostream>
#include <random>
#include <stdexcept>

namespace fs=std::filesystem;
namespace {
using Files=std::array<std::string,3>;
Files readSet(const fs::path& root, const char* name) {
    Files result;
    const std::array exts={".png",".pfm",".json"};
    for (size_t i=0;i<exts.size();++i) {
        std::ifstream input(root/(name+std::string(exts[i])),std::ios::binary);
        if (!input) throw std::runtime_error("missing export component");
        result[i]={std::istreambuf_iterator<char>(input),{}};
    }
    return result;
}
void require(bool ok,const char* msg) { if (!ok) throw std::runtime_error(msg); }

void run(const fs::path& root) {
    const auto a=pt::Film::testPattern(24,19);
    const auto b=pt::Film::testPattern(17,23);
    pt::saveFilm(a,root/"first.png","{\"id\":1}");
    pt::saveFilm(b,root/"second.png","{\"id\":2}");
    const auto expectedA=readSet(root,"first");
    const auto expectedB=readSet(root,"second");
    pt::saveFilm(a,root/"published.png","{\"id\":1}");
    pt::Film overflow(2,2);
    overflow.add(1,0,{2*static_cast<double>(std::numeric_limits<float>::max()),0,0});
    bool rejected=false;
    pt::ExportPlan approved(root/"published.png");
    approved.authorizeOverwrite();
    try { pt::saveFilm(overflow,approved,"{}"); }
    catch (const std::overflow_error& e) { rejected=std::string(e.what()).find("1,0")!=std::string::npos; }
    require(rejected && readSet(root,"published")==expectedA,"overflow replaced previous export");

    for (int round=0;round<8;++round) {
        pt::ExportPlan plan(root/"published.png");
        plan.authorizeOverwrite();
        auto publish=[&](const pt::Film& film,int id) {
            try { pt::saveFilm(film,plan,"{\"id\":"+std::to_string(id)+"}"); return true; }
            catch (const std::runtime_error&) { return false; }
        };
        auto left=std::async(std::launch::async,publish,std::cref(a),1);
        auto right=std::async(std::launch::async,publish,std::cref(b),2);
        const bool wroteLeft=left.get(), wroteRight=right.get();
        require(wroteLeft!=wroteRight,"both writers used the same overwrite approval");
        const auto final=readSet(root,"published");
        require(final==expectedA || final==expectedB,"mixed generation after competing exports");
    }
    const auto shot=root/"review.png";
    const auto sidecar=root/"review.pfm";
    const auto later=root/"review.json";
    { std::ofstream(sidecar)<<"original"; }
    const pt::ExportPlan inspected(shot);
    require(inspected.conflicts()==std::vector<fs::path>{fs::canonical(sidecar)},"wrong confirmation list");
    bool submitted=false;
    auto save=[&](const pt::ExportPlan& plan) { submitted=true; pt::saveFilm(a,plan,"{}"); };
    inspected.confirmOverwrite(false,save);
    std::string original;
    std::ifstream(sidecar)>>original;
    require(!submitted && original=="original" && !fs::exists(shot) && !fs::exists(later),"cancel changed files");
    { std::ofstream(later)<<"late"; }
    rejected=false;
    try { inspected.confirmOverwrite(true,save); } catch (const std::runtime_error&) { rejected=true; }
    auto bytes=[](const fs::path& p) {
        std::ifstream input(p,std::ios::binary); return std::string(std::istreambuf_iterator<char>(input),{});
    };
    require(submitted && rejected && bytes(later)=="late" && bytes(sidecar)=="original" && !fs::exists(shot),
            "late sibling overwritten");
    fs::remove(later);
    fs::rename(sidecar,root/"kept.pfm");
    { std::ofstream(sidecar)<<"new file"; }
    rejected=false;
    try { inspected.confirmOverwrite(true,save); } catch (const std::runtime_error&) { rejected=true; }
    require(rejected && bytes(sidecar)=="new file" && bytes(root/"kept.pfm")=="original" && !fs::exists(shot),
            "replacement inherited earlier approval");
    pt::ExportPlan(shot).confirmOverwrite(true,save);
    require(bytes(sidecar)==expectedA[1] && bytes(root/"kept.pfm")=="original","fresh confirmation failed");

    fs::create_directory(root/"blocked.pfm");
    { std::ofstream(root/"blocked.pfm"/"keep.txt")<<"preserve"; }
    rejected=false;
    try { pt::saveFilm(b,root/"blocked.png","{}"); } catch (const std::invalid_argument&) { rejected=true; }
    require(rejected && fs::exists(root/"blocked.pfm"/"keep.txt") && !fs::exists(root/"blocked.png"),"directory preservation");
#ifndef _WIN32
    fs::create_symlink(root/"first.json",root/"linked.json");
    rejected=false;
    try { pt::saveFilm(b,root/"linked.png","{}"); } catch (const std::invalid_argument&) { rejected=true; }
    require(rejected && fs::is_symlink(root/"linked.json") && readSet(root,"first")==expectedA,"symlink protection");
#endif
    for (const auto& child : fs::directory_iterator(root))
        require(!child.path().filename().string().starts_with(".pt-export-"),"abandoned staging directory");
}
}
int main() {
    auto root=fs::temp_directory_path()/("pt-film-test-"+std::to_string(std::random_device{}()));
    require(fs::create_directory(root),"temporary folder collision");
    try { run(root); } catch (...) { fs::remove_all(root); throw; }
    fs::remove_all(root);
    std::cout<<"cancel, late conflict, stale approval, overflow, concurrent writers and invalid targets passed\n";
}
