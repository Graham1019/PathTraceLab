#include "pt/render.hpp"
#include <condition_variable>
#include <future>
#include <iostream>
#include <mutex>

using namespace pt;
void check(bool v,const char* msg) { if(!v) throw std::runtime_error(msg); }
void identical(const Film& a,const Film& b,int n) {
    check(a.width()==b.width()&&a.height()==b.height(),"film dimensions differ");
    for(int y=0;y<a.height();++y) for(int x=0;x<a.width();++x) {
        check(a.count(x,y)==std::uint64_t(n)&&b.count(x,y)==std::uint64_t(n),"wrong sample count");
        Vec3 u=a.mean(x,y),v=b.mean(x,y);
        check(u.x==v.x && u.y==v.y && u.z==v.z,"floating-point film changed");
    }
}
int main() {
    RenderSettings s;
    s.width=37; s.height=29; s.spp=5; s.threads=1;
    Renderer renderer;
    auto baseline=renderer.wait(renderer.start(s));
    s.reverseTiles=true; s.threads=5;
    auto reversed=renderer.wait(renderer.start(s));
    identical(baseline->film,reversed->film,s.spp);
    check(baseline->stats.trace.primitives==reversed->stats.trace.primitives,"different ray work");
    // Independently enumerate sample indices in the contract for every pixel.
    auto scene=makeScene(s.scene);
    Intersector accel(scene.primitives,s.accel);
    Film reference(s.width,s.height);
    PathStats stats;
    for(int y=0;y<s.height;++y) for(int x=0;x<s.width;++x) for(int i=0;i<s.spp;++i) {
        std::uint64_t p=y*s.width+x;
        auto ray=scene.camera.ray((x+sample1D(p,i,0,s.seed))/s.width,(y+sample1D(p,i,1,s.seed))/s.height,double(s.width)/s.height);
        reference.add(x,y,radiance(scene,&accel,ray,p,i,s.seed,s.maxDepth,s.integrator,stats));
    }
    identical(reference,reversed->film,s.spp);

    std::promise<void> blocked,release,newBlocked,newRelease;
    auto resume=release.get_future().share();
    auto newResume=newRelease.get_future().share();
    Renderer delayed([&](std::uint64_t gen,int pass){
        if(gen==1) { blocked.set_value(); resume.wait(); }
        if(gen==2 && pass==1) { newBlocked.set_value(); newResume.wait(); }
    });
    delayed.start(s);
    blocked.get_future().wait(); // old pass owns a filled snapshot and is about to publish
    auto different=s;
    different.width=19; different.height=13; different.scene="gallery";
    auto g=delayed.start(different);
    delayed.pause(true);
    check(!delayed.snapshot(),"old generation visible after reset");
    release.set_value();
    delayed.pause(false);
    newBlocked.get_future().wait(); // old coordinator has exited; new publication is still held
    bool rejectedStale=!delayed.snapshot();
    newRelease.set_value();
    check(rejectedStale,"old snapshot leaked between generations");
    auto fresh=delayed.wait(g);
    check(fresh->generation==g,"stale publication");
    identical(fresh->film,renderer.wait(renderer.start(different))->film,different.spp);
    // Lifetime of earlier published snapshots is independent of reset and cancellation.
    identical(reference,reversed->film,s.spp);
    delayed.cancel();
    check(!delayed.snapshot(),"cancel retained current snapshot");
    different.scene="does-not-exist";
    bool reported=false;
    try { delayed.wait(delayed.start(different)); } catch(const std::invalid_argument&) { reported=true; }
    check(reported,"worker failure was lost");
    std::cout<<"identical RGB64 film, ordered sample IDs, stale pass, reset, cancel and error propagation passed\n";
}
