#pragma once
#include "path_film.hpp"
#include <filesystem>

namespace pt::metal {
NSDictionary* profile_display(const Context&, const PathFilm&, double exposure);
NSDictionary* capture_frame(const Context&, const Scene&, const RenderSettings&, const std::filesystem::path&);
}
