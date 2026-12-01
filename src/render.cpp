#include "pt/render.hpp"
#include "pt_version.hpp"
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <exception>
#include <iomanip>
#include <mutex>
#include <sstream>
#include <thread>

namespace pt {
namespace {
using Clock=std::chrono::steady_clock;
double elapsed(Clock::time_point since) { return std::chrono::duration<double>(Clock::now()-since).count(); }

// One pool per active generation. Each pass has an exclusive writer per tile.
// The coordinator waits for every worker before reading the film or per-worker counters.
class TilePool {
    std::mutex mutex_;
    std::condition_variable ready_,done_;
    unsigned epoch_=0;
    int remaining_=0;
    bool stop_=false;
    std::function<void(int)> pass_;
    std::exception_ptr error_;
    std::vector<std::thread> workers_;
    void join() {
        { std::lock_guard lock(mutex_); stop_=true; }
        ready_.notify_all();
        for(auto& worker:workers_) worker.join();
    }
    void worker(int id) {
        unsigned previous=0;
        std::unique_lock lock(mutex_);
        for(;;) {
            ready_.wait(lock,[&]{return stop_||previous!=epoch_;});
            if(stop_) return;
            previous=epoch_;
            lock.unlock();
            std::exception_ptr failure;
            try { pass_(id); } catch(...) { failure=std::current_exception(); }
            lock.lock();
            if(failure && !error_) error_=failure;
            if(--remaining_==0) done_.notify_one();
        }
    }
public:
    explicit TilePool(int count) {
        workers_.reserve(count);
        try { for(int i=0;i<count;++i) workers_.emplace_back([this,i]{worker(i);}); }
        catch(...) { join(); throw; }
    }
    ~TilePool() { join(); }
    void run(std::function<void(int)> pass) {
        std::unique_lock lock(mutex_);
        pass_=std::move(pass);
        remaining_=static_cast<int>(workers_.size());
        ++epoch_;
        ready_.notify_all();
        done_.wait(lock,[&]{return remaining_==0;});
        if(error_) std::rethrow_exception(error_);
        pass_={};
    }
};
void check(const RenderSettings& s) {
    Film::checkedSize(s.width,s.height);
    if(s.spp<1||s.spp>10000000||s.threads<1||s.threads>256||s.maxDepth<0||s.maxDepth>256||s.timeMs<0
        || !std::isfinite(s.galleryRoughness)||s.galleryRoughness<0||s.galleryRoughness>1
        || !finite({s.yaw,s.pitch,s.zoom})||s.zoom<=0)
        throw std::invalid_argument("invalid render settings");
}
struct Job {
    RenderSettings s;
    std::uint64_t generation;
    std::atomic<bool> canceled{false};
    Job(RenderSettings v,std::uint64_t g):s(std::move(v)),generation(g){}
};
}

Camera orbitCamera(Camera c,const RenderSettings& s) {
    if(s.yaw==0 && s.pitch==0 && s.zoom==1) return c;
    auto d=c.eye-c.target;
    const auto r=length(d)*s.zoom;
    const auto phi=std::atan2(d.x,d.z)+s.yaw;
    const auto theta=std::clamp(std::atan2(d.y,std::hypot(d.x,d.z))+s.pitch,-1.56,1.56);
    c.eye=c.target+Vec3{std::sin(phi)*std::cos(theta),std::sin(theta),std::cos(phi)*std::cos(theta)}*r;
    return c;
}

struct Renderer::State {
    mutable std::mutex mutex;
    std::condition_variable changed;
    std::shared_ptr<Job> current,pending;
    std::shared_ptr<const Snapshot> published;
    std::exception_ptr error;
    std::uint64_t generation=0;
    bool paused=false,shutdown=false;
    std::function<void(std::uint64_t,int)> beforePublish;
    std::thread coordinator;
    explicit State(std::function<void(std::uint64_t,int)> hook):beforePublish(std::move(hook)),coordinator([this]{loop();}) {}
    ~State() {
        {
            std::lock_guard lock(mutex);
            shutdown=true;
            if(current) current->canceled=true;
        }
        changed.notify_all();
        coordinator.join();
    }
    void loop() {
        for(;;) {
            std::shared_ptr<Job> job;
            {
                std::unique_lock lock(mutex);
                changed.wait(lock,[&]{return shutdown||pending;});
                if(shutdown) return;
                job=std::move(pending);
            }
            try { run(*job); }
            catch(...) {
                std::lock_guard lock(mutex);
                if(current==job) error=std::current_exception();
                changed.notify_all();
            }
        }
    }
    void run(Job& job) {
        const auto& s=job.s;
        const auto scene=makeScene(s.scene,s.galleryRoughness);
        const auto camera=orbitCamera(scene.camera,s);
        const Intersector accel(scene.primitives,s.accel);
        Film film(s.width,s.height);
        constexpr int side=16;
        const int cols=(s.width+side-1)/side, tiles=cols*((s.height+side-1)/side);
        const int workerCount=std::min(s.threads,tiles);
        std::vector<PathStats> stats(workerCount);
        const auto begin=Clock::now();
        TilePool pool(workerCount);
        double pauseSeconds=0, lastPublication=0;
        for(int sample=0;sample<s.spp;++sample) {
            {
                std::unique_lock lock(mutex);
                if(paused) {
                    const auto start=Clock::now();
                    changed.wait(lock,[&]{return !paused||job.canceled.load();});
                    pauseSeconds+=elapsed(start);
                }
            }
            if(job.canceled) return;
            std::atomic<int> next{0};
            pool.run([&](int worker){
                for(;;) {
                    if(job.canceled) return;
                    int tile=next.fetch_add(1,std::memory_order_relaxed);
                    if(tile>=tiles) return;
                    if(s.reverseTiles) tile=tiles-1-tile;
                    const int x0=(tile%cols)*side,y0=(tile/cols)*side;
                    for(int y=y0;y<std::min(y0+side,s.height);++y) {
                        if(job.canceled) return;
                        for(int x=x0;x<std::min(x0+side,s.width);++x) {
                            const auto pixel=std::uint64_t(y)*s.width+x;
                            const auto ray=camera.ray((x+sample1D(pixel,sample,0,s.seed))/s.width,
                                (y+sample1D(pixel,sample,1,s.seed))/s.height,double(s.width)/s.height);
                            film.add(x,y,radiance(scene,&accel,ray,pixel,sample,s.seed,s.maxDepth,s.integrator,stats[worker]));
                        }
                    }
                }
            });
            if(job.canceled) return;
            const double seconds=elapsed(begin)-pauseSeconds;
            const bool complete=sample+1==s.spp || (s.timeMs>0 && 1000*seconds>=s.timeMs);
            if(sample>0 && !complete && seconds-lastPublication<0.05) continue;
            PathStats total;
            for(const auto& p:stats) {
                total.trace.nodes+=p.trace.nodes;
                total.trace.primitives+=p.trace.primitives;
                total.depthLimits+=p.depthLimits;
            }
            auto result=std::make_shared<Snapshot>(Snapshot{job.generation,film,sample+1,seconds,
                accel.buildMilliseconds(),accel.memoryBytes(),total,complete});
            if(beforePublish) beforePublish(job.generation,sample+1);
            {
                std::lock_guard lock(mutex);
                if(job.canceled || current.get()!=&job) return;
                published=std::move(result);
            }
            changed.notify_all();
            lastPublication=seconds;
            if(complete) return;
        }
    }
};
Renderer::Renderer(std::function<void(std::uint64_t,int)> hook):state_(std::make_unique<State>(std::move(hook))) {}
Renderer::~Renderer()=default;
std::uint64_t Renderer::start(RenderSettings s) {
    check(s);
    auto& p=*state_;
    std::lock_guard lock(p.mutex);
    auto job=std::make_shared<Job>(std::move(s),p.generation+1);
    if(p.current) p.current->canceled=true;
    p.pending=p.current=job;
    p.generation=job->generation;
    p.published.reset(); p.error=nullptr; p.paused=false;
    p.changed.notify_all();
    return p.generation;
}
void Renderer::cancel() {
    auto& p=*state_;
    std::lock_guard lock(p.mutex);
    if(p.current) p.current->canceled=true;
    p.current.reset(); p.pending.reset(); p.published.reset(); p.error=nullptr;
    p.changed.notify_all();
}
void Renderer::pause(bool paused) {
    std::lock_guard lock(state_->mutex);
    state_->paused=paused;
    state_->changed.notify_all();
}
std::shared_ptr<const Snapshot> Renderer::snapshot() const {
    std::lock_guard lock(state_->mutex);
    if(state_->error) std::rethrow_exception(state_->error);
    return state_->published;
}
std::shared_ptr<const Snapshot> Renderer::wait(std::uint64_t generation) const {
    auto& p=*state_;
    std::unique_lock lock(p.mutex);
    p.changed.wait(lock,[&]{return !p.current||p.generation!=generation||p.error||(p.published&&p.published->complete);});
    if(!p.current||p.generation!=generation) throw std::runtime_error("render canceled");
    if(p.error) std::rethrow_exception(p.error);
    return p.published;
}
std::string metadata(const RenderSettings& s,const Snapshot& f,double exposure) {
    const char* modes[]={"bsdf","nee","mis","albedo","normal","depth"};
    const char* indices[]={"brute","equal","sah"};
    std::ostringstream out;
    out.imbue(std::locale::classic());
    out<<std::setprecision(17)<<"{\"scene\":\""<<s.scene<<"\",\"width\":"<<s.width<<",\"height\":"<<s.height
       <<",\"source_sha\":\""<<PT_SHA<<"\",\"configuration\":\""<<PT_CONFIG<<"\",\"integrator\":\""<<modes[int(s.integrator)]
       <<"\",\"accel\":\""<<indices[int(s.accel)]<<"\",\"spp\":"<<f.spp<<",\"target_spp\":"<<s.spp
       <<",\"threads\":"<<s.threads<<",\"seed\":"<<s.seed<<",\"max_depth\":"<<s.maxDepth<<",\"time_ms\":"<<s.timeMs
       <<",\"gallery_roughness\":"<<s.galleryRoughness<<",\"yaw\":"<<s.yaw<<",\"pitch\":"<<s.pitch<<",\"zoom\":"<<s.zoom<<",\"display_exposure_ev\":"<<exposure
       <<",\"generation\":"<<f.generation<<",\"seconds\":"<<f.seconds<<",\"samples_per_second\":"
       <<(double(s.width)*s.height*f.spp/std::max(f.seconds,1e-12))<<",\"build_ms\":"<<f.buildMs
       <<",\"bvh_bytes\":"<<f.bvhBytes<<",\"nodes\":"<<f.stats.trace.nodes<<",\"primitive_tests\":"<<f.stats.trace.primitives
       <<",\"depth_limits\":"<<f.stats.depthLimits<<"}";
    return out.str();
}
}
