#pragma once

#include "pt/film.hpp"

#include <GLFW/glfw3.h>
#include <imgui.h>
#include <filesystem>
#include <vector>

namespace pt::viewer {

struct Size {
    int width{}, height{};
    bool drawable() const { return width > 0 && height > 0; }
};

struct PointerEvent {
    ImVec2 position;
    bool down{};
    float wheel{};
};

class Window {
public:
    Window();
    ~Window();
    Window(const Window&) = delete;
    Window& operator=(const Window&) = delete;
    GLFWwindow* handle() const { return window_; }
    Size framebuffer() const;
    Size logicalSize() const;
    void beginFrame(const PointerEvent* input = nullptr);
    void upload(const Film& film, double exposure);
    void uploadPixels(Size size, const std::vector<unsigned char>& pixels);
    void image(ImDrawList& draw, ImVec2 topLeft, ImVec2 bottomRight) const;
    void draw();
    void swap();
    std::vector<unsigned char> readFramebuffer() const; // RGB, top row first.
private:
    void close();
    GLFWwindow* window_{};
    unsigned int texture_{};
    Size textureSize_{};
    bool glfwReady_{}, imguiReady_{}, platformReady_{}, backendReady_{};
};

void saveFramebuffer(const std::filesystem::path& path, Size size,
                     const std::vector<unsigned char>& pixels);
void interactive(Window& window, const std::filesystem::path* validationDirectory);
void verifyPattern(Window& window, const std::filesystem::path& directory);

} // namespace pt::viewer
