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
#include <sys/stat.h>
#ifdef __linux__
#include <linux/fs.h>
#include <sys/syscall.h>
#else
#include <cstdio>
#endif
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
// Keep the inspected file open so its object identifier cannot be recycled while a
// dialog, render or readback is pending. Also catch in-place size/mtime changes.
struct OutputIdentity {
#ifdef _WIN32
    HANDLE handle = INVALID_HANDLE_VALUE;
    BY_HANDLE_FILE_INFORMATION info{};
    ~OutputIdentity() { if (handle != INVALID_HANDLE_VALUE) CloseHandle(handle); }
    bool same(const OutputIdentity& b) const {
        const auto& a = info;
        const auto& x = b.info;
        return a.dwVolumeSerialNumber == x.dwVolumeSerialNumber && a.nFileIndexHigh == x.nFileIndexHigh
            && a.nFileIndexLow == x.nFileIndexLow && a.nFileSizeHigh == x.nFileSizeHigh
            && a.nFileSizeLow == x.nFileSizeLow && CompareFileTime(&a.ftLastWriteTime,&x.ftLastWriteTime) == 0;
    }
#else
    int fd = -1;
    struct stat info{};
    ~OutputIdentity() { if (fd != -1) ::close(fd); }
    bool same(const OutputIdentity& b) const {
#ifdef __APPLE__
        const auto aTime = info.st_mtimespec, bTime = b.info.st_mtimespec;
#else
        const auto aTime = info.st_mtim, bTime = b.info.st_mtim;
#endif
        return info.st_dev == b.info.st_dev && info.st_ino == b.info.st_ino && info.st_size == b.info.st_size
            && aTime.tv_sec == bTime.tv_sec && aTime.tv_nsec == bTime.tv_nsec;
    }
#endif
};
namespace {
std::string pathText(const fs::path& path) {
    const auto text=path.u8string();
    return {text.begin(),text.end()};
}
std::shared_ptr<const OutputIdentity> inspect(const fs::path& path) {
    const auto status=fs::symlink_status(path);
    if (status.type()==fs::file_type::not_found) return {};
    if (!fs::is_regular_file(status)) throw std::invalid_argument("invalid output destination: "+pathText(path));
    auto file=std::make_shared<OutputIdentity>();
#ifdef _WIN32
    file->handle=CreateFileW(path.c_str(),FILE_READ_ATTRIBUTES, FILE_SHARE_READ|FILE_SHARE_WRITE|FILE_SHARE_DELETE,
        nullptr,OPEN_EXISTING,FILE_FLAG_OPEN_REPARSE_POINT|FILE_FLAG_BACKUP_SEMANTICS,nullptr);
    if (file->handle==INVALID_HANDLE_VALUE || !GetFileInformationByHandle(file->handle,&file->info))
        throw std::system_error(GetLastError(),std::system_category(),"inspect output");
    if (file->info.dwFileAttributes & (FILE_ATTRIBUTE_REPARSE_POINT|FILE_ATTRIBUTE_DIRECTORY))
        throw std::invalid_argument("invalid output destination: "+pathText(path));
#else
    file->fd=::open(path.c_str(),O_RDONLY|O_CLOEXEC|O_NONBLOCK|O_NOFOLLOW);
    if (file->fd==-1 || ::fstat(file->fd,&file->info)!=0)
        throw std::system_error(errno,std::generic_category(),"inspect output");
    if (!S_ISREG(file->info.st_mode)) throw std::invalid_argument("invalid output destination: "+pathText(path));
#endif
    return file;
}

// Each rename refuses an occupied destination in the filesystem operation itself.
void moveNew(const fs::path& from,const fs::path& to) {
#ifdef _WIN32
    if (!MoveFileExW(from.c_str(),to.c_str(),0))
        throw fs::filesystem_error("move without replacement",from,to,{int(GetLastError()),std::system_category()});
#else
#ifdef __APPLE__
    const int rc=::renamex_np(from.c_str(),to.c_str(),RENAME_EXCL);
#else
    const auto rc=::syscall(SYS_renameat2,AT_FDCWD,from.c_str(),AT_FDCWD,to.c_str(),RENAME_NOREPLACE);
#endif
    if (rc!=0) throw fs::filesystem_error("move without replacement",from,to,{errno,std::generic_category()});
#endif
}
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
    fs::path destination, staged, backup, withdrawn;
    std::shared_ptr<const OutputIdentity> newFile;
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
#ifdef _WIN32
            if (fs::create_directory(folder)) return folder;
#else
            if (::mkdir(folder.c_str(),0700)==0) return folder;
            if (errno!=EEXIST) throw fs::filesystem_error("create private staging directory",folder,{errno,std::generic_category()});
#endif
        }
        throw std::runtime_error("could not allocate temporary film directory");
    }

    bool rollback() {
        bool ok=true;
        for (auto& file : files_) {
            if (file.published) {
                // Inspect after withdrawing: a foreign writer may have replaced the
                // destination since publication. Put its object back without clobbering.
                try {
                    moveNew(file.destination,file.withdrawn);
                    bool ours=false;
                    try {
                        const auto removed=inspect(file.withdrawn);
                        ours=removed && file.newFile->same(*removed);
                    } catch (...) { /* A symlink or another kind of replacement belongs to its writer. */ }
                    if (ours) {
                        file.newFile.reset();
                        fs::remove(file.withdrawn);
                    } else {
                        moveNew(file.withdrawn,file.destination);
                        ok=false;
                    }
                } catch (...) { ok=false; }
            }
            if (file.backedUp) {
                try { moveNew(file.backup,file.destination); }
                catch (...) { ok=false; }
            }
        }
        return ok;
    }
public:
    explicit StagedExport(const ExportPlan& plan):directory_(makeDirectory(plan.paths()[0].parent_path())) {
        for (size_t i=0;i<files_.size();++i) {
            const auto ext=plan.paths()[i].extension().string();
            files_[i]={plan.paths()[i],directory_/("new"+ext),directory_/("old"+ext),directory_/("withdrawn"+ext),{}};
        }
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

    void publish(const ExportPlan& plan) {
        PublishLock lock(plan.paths()[0].parent_path());
        for (size_t i=0;i<files_.size();++i) plan.checkIdentity(i,files_[i].destination);
        const auto conflicts=plan.conflicts();
        try {
            for (size_t i=0;i<files_.size();++i) {
                auto& file=files_[i];
                if (std::find(conflicts.begin(),conflicts.end(),file.destination)!=conflicts.end()) {
                    moveNew(file.destination,file.backup);
                    file.backedUp=true;
                    // Close the preflight-to-rename race using the object actually moved.
                    plan.checkIdentity(i,file.backup);
                }
                file.newFile=inspect(file.staged);
                moveNew(file.staged,file.destination);
                file.published=true;
            }
            committed_=true;
        } catch (...) {
            if (!rollback())
                throw std::runtime_error("output changed during recovery; inspect files in "+pathText(directory_));
            throw;
        }
    }
};
}

ExportPlan::ExportPlan(const fs::path& path) {
    if ((path.extension()!=".png"&&path.extension()!=".pfm") || path.stem().empty())
        throw std::invalid_argument("output must name a .png or .pfm file");
    const auto parent=fs::canonical(path.has_parent_path()?path.parent_path():fs::path{"."});
    constexpr std::array exts={".png",".pfm",".json"};
    for (size_t i=0;i<paths_.size();++i) {
        paths_[i]=parent/path.filename().replace_extension(exts[i]);
        existing_[i]=inspect(paths_[i]);
    }
}
std::vector<fs::path> ExportPlan::conflicts() const {
    std::vector<fs::path> result;
    for (size_t i=0;i<paths_.size();++i) if (existing_[i]) result.push_back(paths_[i]);
    return result;
}
void ExportPlan::requireAuthorized() const {
    if (authorized_) return;
    const auto found=conflicts();
    if (found.empty()) return;
    std::string message="overwrite approval required";
    for (const auto& file:found) message+="\n"+pathText(file);
    throw std::runtime_error(message);
}
void ExportPlan::confirmOverwrite(bool replace,const std::function<void(const ExportPlan&)>& save) const {
    if (!replace) return;
    auto approved=*this;
    approved.authorizeOverwrite();
    save(approved);
}
void validateOutput(const fs::path& path) { (void)ExportPlan{path}; }
void ExportPlan::checkIdentity(size_t index,const fs::path& current) const {
    const auto& before=existing_.at(index);
    auto now=inspect(current);
    if (bool(before)!=bool(now) || (before && !before->same(*now)))
        throw std::runtime_error("output changed; review destinations again: "+pathText(paths_[index]));
}
void saveFilm(const Film& f,const fs::path& path,const std::string& metadata,double exposure) {
    saveFilm(f,ExportPlan(path),metadata,exposure);
}
void saveFilm(const Film& f,const ExportPlan& plan,const std::string& metadata,double exposure) {
    plan.requireAuthorized();
    static_assert(sizeof(float)==4 && std::numeric_limits<float>::is_iec559);
    const auto png=encodePng(f,exposure);
    StagedExport staged(plan);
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
    staged.publish(plan);
}
}
