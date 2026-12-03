#pragma once
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <stdexcept>

namespace pt {
struct Vec3 {
    double x{}, y{}, z{};
    double& operator[](int axis) { return axis == 0 ? x : axis == 1 ? y : z; }
    double operator[](int axis) const { return axis == 0 ? x : axis == 1 ? y : z; }
};
inline Vec3 operator+(Vec3 a, Vec3 b) { return {a.x+b.x,a.y+b.y,a.z+b.z}; }
inline Vec3 operator-(Vec3 a) { return {-a.x,-a.y,-a.z}; }
inline Vec3 operator-(Vec3 a, Vec3 b) { return a + -b; }
inline Vec3 operator*(Vec3 a, double b) { return {a.x*b,a.y*b,a.z*b}; }
inline Vec3 operator*(double b, Vec3 a) { return a*b; }
inline Vec3 operator*(Vec3 a, Vec3 b) { return {a.x*b.x,a.y*b.y,a.z*b.z}; }
inline Vec3 operator/(Vec3 a, double b) { return {a.x/b,a.y/b,a.z/b}; }
inline double dot(Vec3 a, Vec3 b) { return a.x*b.x+a.y*b.y+a.z*b.z; }
inline Vec3 cross(Vec3 a, Vec3 b) { return {a.y*b.z-a.z*b.y,a.z*b.x-a.x*b.z,a.x*b.y-a.y*b.x}; }
inline double length(Vec3 v) { return std::sqrt(dot(v,v)); }
inline bool finite(Vec3 v) { return std::isfinite(v.x)&&std::isfinite(v.y)&&std::isfinite(v.z); }
inline Vec3 normalized(Vec3 v) {
    double len=length(v);
    if (!(len>0) || !std::isfinite(len)) throw std::domain_error("invalid normalization");
    return v/len;
}
inline double maxComponent(Vec3 v) { return std::max({v.x,v.y,v.z}); }
}

namespace pt {
// SplitMix64 finalizer. Fold separately tagged integer coordinates into one key.
inline std::uint64_t mixBits(std::uint64_t x) {
    x = (x ^ (x >> 30)) * 0xbf58476d1ce4e5b9ULL;
    x = (x ^ (x >> 27)) * 0x94d049bb133111ebULL;
    return x ^ (x >> 31);
}
inline double sample1D(std::uint64_t pixel, std::uint64_t index,
                       std::uint32_t dimension, std::uint64_t seed) {
    auto key = mixBits(seed ^ 0xd1b54a32d192ed03ULL);
    key = mixBits(key ^ pixel);
    key = mixBits(key ^ index ^ 0x9e3779b97f4a7c15ULL);
    return static_cast<double>(mixBits(key ^ dimension) >> 11) * 0x1p-53;
}
}
