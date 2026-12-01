#pragma once
#include "path_film.hpp"

namespace pt::metal {
NSMutableDictionary* film_metadata(const Context&, const RenderSettings&, const PathSnapshot&, double exposure);
void save_snapshot(const PathSnapshot&, const std::filesystem::path&, NSDictionary* fields, double exposure);
}
