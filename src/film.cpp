#include "pt/film.hpp"
#include <array>
#include <bit>
#include <fstream>
#include <limits>
#include <random>
#include <system_error>
#ifdef _WIN32
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#else
#include <cerrno>
#include <fcntl.h>
#include <sys/file.h>
#include <unistd.h>
#endif

namespace pt {
namespace fs = std::filesystem;
using Bytes = std::vector<unsigned char>;
std::size_t Film::checkedSize(int w, int h) {
    // Bound both output byte counts and the memory required by progressive snapshots.
    if (w<1 || h<1 || w>16384 || h>16384 || std::uint64_t(w)*h>16777216)
        throw std::invalid_argument("image must fit 16384 per axis and 16777216 total pixels");
    return std::size_t(w)*h;
}
Film::Film(int w,int h): w_(w),h_(h),pixels_(checkedSize(w,h)) {}
std::size_t Film::index(int x,int y) const {
    if(x<0||x>=w_||y<0||y>=h_) throw std::out_of_range("film coordinates");
    return std::size_t(y)*w_+x;
}
void Film::add(int x,int y,Vec3 value) {
    auto& p=pixels_[index(x,y)];
    const Vec3 sum=p.sum+value;
    if(!finite(value)||!finite(sum)||p.count==UINT64_MAX)
        throw std::domain_error("invalid Film accumulation at ("+std::to_string(x)+","+std::to_string(y)+") sample "+std::to_string(p.count));
    p.sum=sum;
    ++p.count;
}
Vec3 Film::mean(int x,int y) const {
    const auto& p=pixels_[index(x,y)];
    return p.count ? p.sum/double(p.count) : Vec3{};
}
std::uint64_t Film::count(int x,int y) const { return pixels_[index(x,y)].count; }
Film Film::testPattern(int w,int h) {
    Film f(w,h);
    for(int y=0;y<h;++y) for(int x=0;x<w;++x)
        f.add(x,y,{4.0*(x+0.5)/w,2.0*(y+0.5)/h,((x/8+y/8)%2) ? 0.18 : 0.03125});
    return f;
}
Bytes Film::display(double exposure) const {
    if (!std::isfinite(exposure)||std::abs(exposure)>32) throw std::invalid_argument("exposure outside [-32,32]");
    Bytes rgb;
    rgb.reserve(pixels_.size()*3);
    const double inverseGain=std::exp2(-exposure);
    for(int y=0;y<h_;++y) for(int x=0;x<w_;++x) {
        const auto v=mean(x,y);
        for(int c=0;c<3;++c) {
            double linear=std::max(0.0,v[c]);
            double mapped=linear/(linear+inverseGain);
            double encoded=mapped<=0.0031308 ? 12.92*mapped : 1.055*std::pow(mapped,1/2.4)-0.055;
            rgb.push_back(static_cast<unsigned char>(std::lround(255*encoded)));
        }
    }
    return rgb;
}
namespace {
void big32(Bytes& b,std::uint32_t x) {
    for(int shift=24;shift>=0;shift-=8) b.push_back(static_cast<unsigned char>(x>>shift));
}
void chunk(Bytes& png,std::string_view name,const Bytes& data) {
    static const auto table=[] {
        std::array<std::uint32_t,256> t{};
        for(unsigned i=0;i<t.size();++i) {
            auto crc=i;
            for(int k=0;k<8;++k) crc=(crc>>1)^((crc&1)?0xedb88320U:0U);
            t[i]=crc;
        }
        return t;
    }();
    big32(png,static_cast<std::uint32_t>(data.size()));
    const auto start=png.size();
    png.insert(png.end(),name.begin(),name.end());
    png.insert(png.end(),data.begin(),data.end());
    std::uint32_t crc=~0u;
    for(auto i=start;i<png.size();++i) crc=table[(crc^png[i])&255]^(crc>>8);
    big32(png,~crc);
}
Bytes encodePng(const Film& f,double exposure) {
    Bytes png{137,80,78,71,13,10,26,10}, header;
    big32(header,f.width()); big32(header,f.height());
    header.insert(header.end(),{8,2,0,0,0});
    chunk(png,"IHDR",header);
    chunk(png,"sRGB",{0});
    const auto rgb=f.display(exposure);
    const int stride=3*f.width();
    Bytes raw;
    raw.reserve(rgb.size()+f.height());
    for(int y=0;y<f.height();++y) {
        raw.push_back(0);
        raw.insert(raw.end(),rgb.begin()+y*stride,rgb.begin()+(y+1)*stride);
    }
    Bytes deflate{0x78,0x01};
    unsigned a=1,b=0;
    for(auto byte:raw) { a=(a+byte)%65521; b=(b+a)%65521; }
    for(std::size_t i=0;i<raw.size();) {
        auto n=static_cast<unsigned>(std::min<std::size_t>(65535,raw.size()-i));
        deflate.insert(deflate.end(),{static_cast<unsigned char>(i+n==raw.size()),static_cast<unsigned char>(n),
            static_cast<unsigned char>(n>>8),static_cast<unsigned char>(~n),static_cast<unsigned char>((~n)>>8)});
        deflate.insert(deflate.end(),raw.begin()+i,raw.begin()+i+n);
        i+=n;
    }
    big32(deflate,(b<<16)|a); chunk(png,"IDAT",deflate); chunk(png,"IEND",{});
    return png;
}
auto openOutput(const fs::path& path) {
    std::ofstream stream;
    stream.exceptions(std::ios::badbit|std::ios::failbit);
    stream.open(path,std::ios::binary|std::ios::trunc);
    return stream;
}
fs::path sibling(fs::path p,const char* suffix) { return p.replace_extension(suffix); }

// Writers finish encoding concurrently. Only the final renames need serialization.
// Lock an actual directory on POSIX so alternate spellings of a path share a lock.
class PublishLock {
#ifdef _WIN32
    HANDLE handle_;
#else
    int fd_;
#endif
public:
    PublishLock(const PublishLock&)=delete;
    PublishLock& operator=(const PublishLock&)=delete;
    explicit PublishLock(const fs::path& directory) {
#ifdef _WIN32
        (void)directory;
        handle_=CreateMutexW(nullptr,FALSE,L"Local\\PathTraceLab-FilmPublish-v1");
        if (!handle_) throw std::system_error(GetLastError(),std::system_category(),"film publish mutex");
        const DWORD result=WaitForSingleObject(handle_,INFINITE);
        if (result!=WAIT_OBJECT_0 && result!=WAIT_ABANDONED) {
            const auto error=GetLastError();
            CloseHandle(handle_);
            throw std::system_error(error,std::system_category(),"film publish lock");
        }
#else
        fd_=::open(directory.c_str(),O_RDONLY | O_DIRECTORY | O_CLOEXEC);
        if (fd_==-1) throw std::system_error(errno,std::generic_category(),"open film output directory");
        while (::flock(fd_,LOCK_EX)==-1) {
            if (errno==EINTR) continue;
            const int error=errno;
            ::close(fd_);
            throw std::system_error(error,std::generic_category(),"lock film output directory");
        }
#endif
    }
    ~PublishLock() {
#ifdef _WIN32
        ReleaseMutex(handle_);
        CloseHandle(handle_);
#else
        ::close(fd_);
#endif
    }
};

struct ExportFile {
    fs::path destination, staged, backup;
    bool backedUp{}, published{};
};

class StagedExport {
    fs::path directory_;
    std::array<ExportFile,3> files_;
    bool committed_{};

    static fs::path makeDirectory(const fs::path& parent) {
        std::random_device entropy;
        for (int attempt=0; attempt<32; ++attempt) {
            const auto folder=parent/(".pt-export-"+std::to_string(entropy())+"-"+std::to_string(entropy()));
            if (fs::create_directory(folder)) return folder;
        }
        throw std::runtime_error("could not allocate temporary film directory");
    }

    bool rollback() {
        std::error_code error;
        bool ok=true;
        for (auto& file : files_) {
            if (file.published) {
                if (!fs::is_regular_file(fs::symlink_status(file.destination,error))
                    || !fs::remove(file.destination,error)) ok=false;
            }
            if (file.backedUp) {
                const auto state=fs::symlink_status(file.destination,error);
                if (state.type()!=fs::file_type::not_found) { ok=false; continue; }
                fs::rename(file.backup,file.destination,error);
                if (error) ok=false;
            }
        }
        return ok;
    }
public:
    StagedExport(const fs::path& target,const fs::path& parent):directory_(makeDirectory(parent)) {
        constexpr std::array exts={".png",".pfm",".json"};
        for (size_t i=0;i<exts.size();++i)
            files_[i]={sibling(target,exts[i]), directory_/("new"+std::string(exts[i])),
                       directory_/("old"+std::string(exts[i]))};
    }
    StagedExport(const StagedExport&)=delete;
    StagedExport& operator=(const StagedExport&)=delete;
    ~StagedExport() {
        std::error_code ignored;
        for (const auto& file : files_) {
            fs::remove(file.staged,ignored);
            if (committed_ && file.backedUp) fs::remove(file.backup,ignored);
        }
        // Never recursively erase unknown entries or recovery backups.
        fs::remove(directory_,ignored);
    }
    const fs::path& png() const { return files_[0].staged; }
    const fs::path& pfm() const { return files_[1].staged; }
    const fs::path& json() const { return files_[2].staged; }

    void publish(const fs::path& target,const fs::path& parent) {
        PublishLock lock(parent);
        validateOutput(target);
        try {
            for (auto& file : files_) {
                if (fs::exists(file.destination)) {
                    fs::rename(file.destination,file.backup);
                    file.backedUp=true;
                }
                fs::rename(file.staged,file.destination);
                file.published=true;
            }
            committed_=true;
        } catch (...) {
            if (!rollback())
                throw std::runtime_error("failed to restore all previous outputs; recovery files in "+directory_.string());
            throw;
        }
    }
};
}
void validateOutput(const fs::path& path) {
    if ((path.extension()!=".png"&&path.extension()!=".pfm") || path.stem().empty())
        throw std::invalid_argument("output must name a .png or .pfm file");
    if(path.has_parent_path()&&!fs::is_directory(path.parent_path()))
        throw std::invalid_argument("output directory does not exist");
    for(auto ext:{".png",".pfm",".json"}) {
        const auto file=sibling(path,ext);
        const auto status=fs::symlink_status(file);
        if(status.type()!=fs::file_type::not_found && !fs::is_regular_file(status))
            throw std::invalid_argument("invalid output destination: "+file.string());
    }
}
void saveFilm(const Film& f,const fs::path& path,const std::string& metadata,double exposure) {
    validateOutput(path);
    static_assert(sizeof(float)==4 && std::numeric_limits<float>::is_iec559);
    const auto png=encodePng(f,exposure);
    const auto parent=path.has_parent_path() ? path.parent_path() : fs::path{"."};
    StagedExport staged(path,parent);
    auto pfm=openOutput(staged.pfm());
    pfm<<"PF\n"<<f.width()<<" "<<f.height()<<"\n-1.0\n";
    for(int y=f.height()-1;y>=0;--y) for(int x=0;x<f.width();++x) {
        auto v=f.mean(x,y);
        for(int c=0;c<3;++c) {
            if(std::abs(v[c])>std::numeric_limits<float>::max()) throw std::overflow_error("PFM float overflow at "+std::to_string(x)+","+std::to_string(y));
            auto bits=std::bit_cast<std::uint32_t>(static_cast<float>(v[c]));
            for(int k=0;k<4;++k) pfm.put(static_cast<char>(bits>>(8*k)));
        }
    }
    pfm.close();
    auto image=openOutput(staged.png());
    image.write(reinterpret_cast<const char*>(png.data()),png.size()); image.close();
    auto info=openOutput(staged.json()); info<<metadata<<'\n'; info.close();
    staged.publish(path,parent);
}
}
