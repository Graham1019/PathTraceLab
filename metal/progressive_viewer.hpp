#pragma once
#include <filesystem>
#include <string>

int run_progressive_viewer(const std::string& shader, const std::filesystem::path& test_dir,
                           const std::filesystem::path& lifecycle_dir = {}, bool diagnostics = false);
