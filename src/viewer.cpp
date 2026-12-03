#include "viewer_window.hpp"
#include "pt_version.hpp"

#include <backends/imgui_impl_glfw.h>
#include <backends/imgui_impl_opengl3.h>

#ifdef __APPLE__
#include <OpenGL/gl3.h>
#else
#ifdef _WIN32
#include <windows.h>
#endif
#include <GL/gl.h>
#endif

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <fstream>
#include <iostream>
#include <stdexcept>
#include <string_view>

namespace fs = std::filesystem;

namespace pt::viewer {

static void glCheck(const char* operation) {
    const GLenum error = glGetError();
    if (error != GL_NO_ERROR)
        throw std::runtime_error(std::string(operation) + " failed with GL error " + std::to_string(error));
}

Window::Window() {
    glfwSetErrorCallback([](int code, const char* message) {
        std::cerr << "GLFW " << code << ": " << message << '\n';
    });
    try {
        if (!glfwInit()) throw std::runtime_error("GLFW initialization failed");
        glfwReady_ = true;
        glfwWindowHint(GLFW_CONTEXT_VERSION_MAJOR, 4);
        glfwWindowHint(GLFW_CONTEXT_VERSION_MINOR, 1);
        glfwWindowHint(GLFW_OPENGL_PROFILE, GLFW_OPENGL_CORE_PROFILE);
        glfwWindowHint(GLFW_OPENGL_FORWARD_COMPAT, GLFW_TRUE);
        glfwWindowHint(GLFW_SRGB_CAPABLE, GLFW_FALSE);
        window_ = glfwCreateWindow(960, 640, "PathTraceLab", nullptr, nullptr);
        if (!window_) throw std::runtime_error("OpenGL 4.1 Core window creation failed");
        glfwMakeContextCurrent(window_);
        glfwSwapInterval(1);

        IMGUI_CHECKVERSION();
        ImGui::CreateContext();
        imguiReady_ = true;
        ImGui::GetIO().IniFilename = nullptr;
        ImGui::StyleColorsDark();
        if (!ImGui_ImplGlfw_InitForOpenGL(window_, true)) throw std::runtime_error("ImGui GLFW init failed");
        platformReady_ = true;
        if (!ImGui_ImplOpenGL3_Init("#version 410 core")) throw std::runtime_error("ImGui OpenGL init failed");
        backendReady_ = true;

        glGenTextures(1, &texture_);
        glBindTexture(GL_TEXTURE_2D, texture_);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, 0x812F); // GL_CLAMP_TO_EDGE
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, 0x812F);
        glDisable(GL_DITHER);
        glCheck("texture initialization");
    } catch (...) {
        close();
        throw;
    }
}

Window::~Window() { close(); }

void Window::close() {
    if (window_) glfwMakeContextCurrent(window_);
    if (texture_) glDeleteTextures(1, &texture_);
    if (backendReady_) ImGui_ImplOpenGL3_Shutdown();
    if (platformReady_) ImGui_ImplGlfw_Shutdown();
    if (imguiReady_) ImGui::DestroyContext();
    if (window_) glfwDestroyWindow(window_);
    if (glfwReady_) glfwTerminate();
}

Size Window::framebuffer() const {
    Size size;
    glfwGetFramebufferSize(window_, &size.width, &size.height);
    return size;
}

Size Window::logicalSize() const {
    Size size;
    glfwGetWindowSize(window_, &size.width, &size.height);
    return size;
}

void Window::beginFrame(const PointerEvent* input) {
    ImGui_ImplOpenGL3_NewFrame();
    ImGui_ImplGlfw_NewFrame();
    if (input) {
        auto& io = ImGui::GetIO();
        io.AddMousePosEvent(input->position.x, input->position.y);
        io.AddMouseButtonEvent(ImGuiMouseButton_Left, input->down);
        if (input->wheel) io.AddMouseWheelEvent(0, input->wheel);
    }
    ImGui::NewFrame();
}

void Window::upload(const Film& film, double exposure) {
    uploadPixels({film.width(), film.height()}, film.display(exposure));
}

void Window::uploadPixels(Size size, const std::vector<unsigned char>& pixels) {
    if (!size.drawable() || pixels.size() != size_t(size.width) * size.height * 3)
        throw std::runtime_error("invalid RGB8 texture dimensions");
    glBindTexture(GL_TEXTURE_2D, texture_);
    glPixelStorei(GL_UNPACK_ALIGNMENT, 1);
    if (textureSize_.width != size.width || textureSize_.height != size.height) {
        glTexImage2D(GL_TEXTURE_2D, 0, GL_RGB8, size.width, size.height, 0,
                     GL_RGB, GL_UNSIGNED_BYTE, pixels.data());
        textureSize_ = {size.width, size.height};
    } else {
        glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, size.width, size.height,
                        GL_RGB, GL_UNSIGNED_BYTE, pixels.data());
    }
    glCheck("RGB8 upload");
}

void Window::image(ImDrawList& draw, ImVec2 topLeft, ImVec2 bottomRight) const {
    draw.AddImage((ImTextureID)(intptr_t)texture_, topLeft, bottomRight, {0, 0}, {1, 1});
}

void Window::draw() {
    auto size = framebuffer();
    ImGui::Render();
    if (!size.drawable()) return;
    glViewport(0, 0, size.width, size.height);
    glClearColor(0.06f, 0.07f, 0.08f, 1.f);
    glClear(GL_COLOR_BUFFER_BIT);
    ImGui_ImplOpenGL3_RenderDrawData(ImGui::GetDrawData());
    glCheck("display draw");
}

void Window::swap() { glfwSwapBuffers(window_); }

std::vector<unsigned char> Window::readFramebuffer() const {
    const auto size = framebuffer();
    if (!size.drawable()) throw std::runtime_error("framebuffer has zero area");
    const size_t stride = size_t(size.width) * 3;
    std::vector<unsigned char> pixels(stride * size.height);
    glReadBuffer(GL_BACK);
    glPixelStorei(GL_PACK_ALIGNMENT, 1);
    glReadPixels(0, 0, size.width, size.height, GL_RGB, GL_UNSIGNED_BYTE, pixels.data());
    glCheck("GL_BACK readback");
    for (int y = 0; y < size.height / 2; ++y) {
        auto first = pixels.begin() + stride * y;
        std::swap_ranges(first, first + stride, pixels.begin() + stride * (size.height - 1 - y));
    }
    return pixels;
}

void saveFramebuffer(const fs::path& path, Size size, const std::vector<unsigned char>& pixels) {
    if (pixels.size() != size_t(size.width) * size.height * 3)
        throw std::runtime_error("framebuffer byte count mismatch");
    std::ofstream output;
    output.exceptions(std::ios::failbit | std::ios::badbit);
    output.open(path, std::ios::binary);
    output << "P6\n" << size.width << ' ' << size.height << "\n255\n";
    output.write(reinterpret_cast<const char*>(pixels.data()), std::streamsize(pixels.size()));
    output.close();
}

void verifyPattern(Window& window, const fs::path& directory) {
    fs::create_directories(directory);
    glfwPollEvents();
    const Film film = Film::testPattern(23, 17);
    const auto expected = film.display(0);
    window.upload(film, 0);
    window.beginFrame();
    window.image(*ImGui::GetBackgroundDrawList(), {0, 0}, ImGui::GetIO().DisplaySize);
    window.draw();
    auto size = window.framebuffer();
    auto logical = window.logicalSize();
    const auto pixels = window.readFramebuffer();
    for (int y = 0; y < film.height(); ++y) {
        for (int x = 0; x < film.width(); ++x) {
            int px = int((x + 0.5) * size.width / film.width());
            int py = int((y + 0.5) * size.height / film.height());
            auto actualIndex = 3 * (size_t(py) * size.width + px);
            auto filmIndex = 3 * (size_t(y) * film.width() + x);
            for (int c = 0; c < 3; ++c) {
                if (pixels[actualIndex + c] != expected[filmIndex + c])
                    throw std::runtime_error("display mismatch at film x=" + std::to_string(x)
                                             + " y=" + std::to_string(y) + " channel=" + std::to_string(c));
            }
        }
    }
    saveFramebuffer(directory / "pattern-framebuffer.ppm", size, pixels);
    window.swap();
    std::ofstream log;
    log.exceptions(std::ios::badbit | std::ios::failbit);
    log.open(directory / "pixel-check.json");
    log << "{\"logical\":[" << logical.width << ',' << logical.height << "],\"framebuffer\":["
        << size.width << ',' << size.height << "],\"tested_rgb_pixels\":" << film.width() * film.height()
        << ",\"max_byte_difference\":0,\"gl_major\":" << glfwGetWindowAttrib(window.handle(), GLFW_CONTEXT_VERSION_MAJOR)
        << ",\"gl_minor\":" << glfwGetWindowAttrib(window.handle(), GLFW_CONTEXT_VERSION_MINOR) << "}\n";
    log.close();
}

} // namespace pt::viewer

int main(int argc, char** argv) {
    try {
        if (argc == 2 && std::string_view(argv[1]) == "--help") {
            std::cout << "pt_viewer [--self-test DIRECTORY | --version]\n";
            return 0;
        }
        if (argc == 2 && std::string_view(argv[1]) == "--version") {
            std::cout << PT_SHA << ' ' << PT_CONFIG << '\n';
            return 0;
        }
        if (argc != 1 && !(argc == 3 && std::string_view(argv[1]) == "--self-test"))
            throw std::invalid_argument("expected --self-test DIRECTORY or no arguments");
        pt::viewer::Window window;
        if (argc == 3) {
            fs::path directory(argv[2]);
            pt::viewer::verifyPattern(window, directory);
            pt::viewer::interactive(window, &directory);
        } else {
            pt::viewer::interactive(window, nullptr);
        }
        return 0;
    } catch (const std::exception& error) {
        std::cerr << "pt_viewer: " << error.what() << '\n';
        return 1;
    }
}
