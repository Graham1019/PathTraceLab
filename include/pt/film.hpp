#pragma once
#include "pt/math.hpp"
#include <array>
#include <filesystem>
#include <functional>
#include <memory>
#include <string>
#include <vector>

namespace pt {
class Film {
    struct Pixel { Vec3 sum{}; std::uint64_t count{}; };
    int w_, h_;
    std::vector<Pixel> pixels_;
    std::size_t index(int x, int y) const;
public:
    Film(int w, int h);
    static std::size_t checkedSize(int w, int h);
    int width() const { return w_; }
    int height() const { return h_; }
    void add(int x, int y, Vec3 value);
    Vec3 mean(int x, int y) const;
    std::uint64_t count(int x, int y) const;
    std::vector<unsigned char> display(double exposure=0) const;
    static Film testPattern(int w, int h);
};
struct OutputIdentity;
class ExportPlan {
    std::array<std::filesystem::path,3> paths_;
    std::array<std::shared_ptr<const OutputIdentity>,3> existing_;
    bool authorized_ = false;
public:
    explicit ExportPlan(const std::filesystem::path&);
    const auto& paths() const { return paths_; }
    std::vector<std::filesystem::path> conflicts() const;
    // Authorize only the existing objects seen when this plan was created.
    void authorizeOverwrite() { authorized_ = true; }
    void requireAuthorized() const;
    void confirmOverwrite(bool replace, const std::function<void(const ExportPlan&)>& save) const;
    void checkIdentity(std::size_t index, const std::filesystem::path& current) const;
};
void saveFilm(const Film&, const ExportPlan&, const std::string& metadata, double exposure=0);
void validateOutput(const std::filesystem::path&);
// A path alone authorizes creation only.
void saveFilm(const Film&, const std::filesystem::path&, const std::string& metadata, double exposure=0);
}
