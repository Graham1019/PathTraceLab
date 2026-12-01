#pragma once
#include "pt/math.hpp"
#include <filesystem>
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
void validateOutput(const std::filesystem::path&);
void saveFilm(const Film&, const std::filesystem::path&, const std::string& metadata, double exposure=0);
}
