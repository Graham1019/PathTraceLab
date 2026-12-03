#include "viewer_window.hpp"
#include "pt/render.hpp"

#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <filesystem>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <optional>
#include <sstream>
#include <stdexcept>
#include <string>
#include <thread>

namespace pt::viewer {
namespace {

namespace fs = std::filesystem;
using Clock = std::chrono::steady_clock;
using Seconds = std::chrono::duration<double>;

struct FrameTiming {
    double conversionMs{}, uploadMs{}, submitMs{}, swapMs{};
    unsigned long uploads{}, frames{};
};

double elapsedMs(Clock::time_point start) {
    return std::chrono::duration<double, std::milli>(Clock::now() - start).count();
}

class Preview {
public:
    Preview(Window& window, bool testing) : window_(window) {
        settings.scene = "cornell";
        settings.width = testing ? 144 : 384;
        settings.height = testing ? 112 : 288;
        settings.spp = testing ? 4096 : 256;
        settings.threads = int(std::clamp(std::thread::hardware_concurrency(), 1u, 8u));
        settings.maxDepth = 8;
        settings.seed = 17;
        settings.integrator = Integrator::Mis;
        settings.accel = Accel::Sah;
        settings.zoom = 1;
        restart();
    }

    void restart() {
        generation = renderer_.start(settings);
        renderer_.pause(paused || suspended_);
        displayed.reset();
        nextUpload_ = {};
        savedMessage_.clear();
    }

    void orbit(double dx, double dy) {
        settings.yaw = std::remainder(settings.yaw - dx * 0.007, 6.283185307179586);
        settings.pitch = std::clamp(settings.pitch + dy * 0.007, -1.35, 1.35);
        restart();
    }

    void zoom(double wheel) {
        settings.zoom = std::clamp(settings.zoom * std::pow(0.88, wheel), 0.3, 3.0);
        restart();
    }

    void pause(bool state) {
        paused = state;
        renderer_.pause(paused || suspended_);
    }

    void setRoughness(double value) {
        settings.galleryRoughness=value;
        restart();
    }

    void setScene(const char* scene) {
        settings.scene = scene;
        settings.yaw = settings.pitch = 0;
        settings.zoom = 1;
        restart();
    }

    void save(const ExportPlan& output) {
        if (!displayed || displayed->generation != generation) throw std::runtime_error("waiting for a current sample");
        saveFilm(displayed->film, output, metadata(settings, *displayed, exposure), exposure);
    }

    // Input, presentation and GL resource ownership stay on the main thread.
    void frame(const PointerEvent* input = nullptr) {
        glfwPollEvents();
        bool invisible = !window_.framebuffer().drawable() || glfwGetWindowAttrib(window_.handle(), GLFW_ICONIFIED);
        if (invisible != suspended_) {
            suspended_ = invisible;
            renderer_.pause(paused || suspended_);
        }
        if (invisible) {
            glfwWaitEventsTimeout(0.04);
            return;
        }

        window_.beginFrame(input);
        const ImVec2 screen = ImGui::GetIO().DisplaySize;
        const float sidebar = std::min(272.f, screen.x * 0.46f);
        controls(sidebar, screen.y);
        updateTexture();
        canvas(sidebar, screen, input);

        auto start = Clock::now();
        window_.draw();
        timing.submitMs += elapsedMs(start);
        if (captureNext_) {
            auto size = window_.framebuffer();
            saveFramebuffer(*captureNext_, size, window_.readFramebuffer());
            captureNext_.reset();
        }
        start = Clock::now();
        window_.swap();
        timing.swapMs += elapsedMs(start);
        ++timing.frames;
    }

    bool suspended() const { return suspended_; }
    void capture(const fs::path& file) { captureNext_ = file; }
    int visibleSpp() const { return displayed ? displayed->spp : 0; }

    RenderSettings settings{};
    uint64_t generation{};
    float exposure{};
    bool paused{};
    std::shared_ptr<const Snapshot> displayed;
    FrameTiming timing;

private:
    void updateTexture() {
        auto now = Clock::now();
        if (!displayed || now >= nextUpload_ || exposure != uploadedExposure_) {
            auto latest = renderer_.snapshot();
            if (latest && latest->generation == generation && latest->spp > 0
                && (!displayed || displayed->spp != latest->spp || exposure != uploadedExposure_)) {
                const auto start = Clock::now();
                auto pixels = latest->film.display(exposure);
                timing.conversionMs += elapsedMs(start);
                auto uploadStart = Clock::now();
                window_.uploadPixels({latest->film.width(), latest->film.height()}, pixels);
                timing.uploadMs += elapsedMs(uploadStart);
                ++timing.uploads;
                displayed = std::move(latest);
                uploadedExposure_ = exposure;
            }
            nextUpload_ = now + std::chrono::milliseconds(80);
        }
    }

    static constexpr auto panelFlags = ImGuiWindowFlags_NoTitleBar | ImGuiWindowFlags_NoMove
        | ImGuiWindowFlags_NoResize | ImGuiWindowFlags_NoCollapse | ImGuiWindowFlags_NoSavedSettings;

    void controls(float width, float height) {
        ImGui::SetNextWindowPos({0, 0});
        ImGui::SetNextWindowSize({width, height});
        ImGui::Begin("Render controls", nullptr, panelFlags);
        ImGui::TextUnformatted("PathTraceLab");
        ImGui::Separator();
        ImGui::PushItemWidth(-1);
        const char* scenes[]{"Cornell Box", "Material Gallery", "Sampling & BVH Lab"};
        const char* ids[]{"cornell", "gallery", "lab"};
        int scene = settings.scene == "cornell" ? 0 : settings.scene == "gallery" ? 1 : 2;
        ImGui::TextUnformatted("Scene");
        if (ImGui::Combo("##scene", &scene, scenes, 3)) setScene(ids[scene]);
        if (settings.scene=="gallery") {
            float roughness=static_cast<float>(settings.galleryRoughness);
            ImGui::TextUnformatted("Copper roughness");
            if (ImGui::SliderFloat("##roughness",&roughness,0,1,"%.2f")) setRoughness(roughness);
        }
        int integrator = int(settings.integrator);
        const char* modes[]{"BSDF only", "Next event estimation", "Multiple importance", "Albedo", "Geometric normal", "Depth"};
        ImGui::TextUnformatted("Integrator");
        if (ImGui::Combo("##integrator", &integrator, modes, 6)) {
            settings.integrator = static_cast<Integrator>(integrator);
            restart();
        }
        int accel = int(settings.accel);
        const char* accelerators[]{"Brute force", "Equal counts BVH", "Binned SAH BVH"};
        ImGui::TextUnformatted("Acceleration");
        if (ImGui::Combo("##accel", &accel, accelerators, 3)) {
            settings.accel = static_cast<Accel>(accel);
            restart();
        }
        static constexpr std::array<Size, 4> sizes{{{256,192},{384,288},{640,480},{960,720}}};
        std::string currentSize = std::to_string(settings.width) + " x " + std::to_string(settings.height);
        ImGui::TextUnformatted("Film size");
        if (ImGui::BeginCombo("##resolution", currentSize.c_str())) {
            for (auto size : sizes) {
                auto label = std::to_string(size.width) + " x " + std::to_string(size.height);
                if (ImGui::Selectable(label.c_str(), settings.width == size.width && settings.height == size.height)) {
                    settings.width = size.width;
                    settings.height = size.height;
                    restart();
                }
            }
            ImGui::EndCombo();
        }
        ImGui::TextUnformatted("Display exposure");
        ImGui::SliderFloat("##exposure", &exposure, -5, 5, "%+.1f EV");
        ImGui::Spacing();
        if (ImGui::Button(paused ? "Resume" : "Pause")) pause(!paused);
        ImGui::SameLine();
        if (ImGui::Button("Reset film")) restart();
        ImGui::SameLine();
        if (ImGui::Button("Home")) {
            settings.yaw = settings.pitch = 0;
            settings.zoom = 1;
            restart();
        }
        ImGui::Text("%d / %d spp", visibleSpp(), settings.spp);
        ImGui::ProgressBar(float(visibleSpp()) / settings.spp, ImVec2(-1, 4), "");
        if (displayed) ImGui::Text("CPU render: %.2f s", displayed->seconds);
        ImGui::Spacing();
        ImGui::TextWrapped("Drag the image to orbit. Scroll over it to zoom.");
        ImGui::Separator();
        ImGui::TextUnformatted("Output path");
        ImGui::InputText("##savepath", outputPath_, sizeof(outputPath_));
        ImGui::BeginDisabled(!displayed);
        if (ImGui::Button("Save PNG + PFM + JSON")) {
            try {
                const std::string bytes(outputPath_);
                ExportPlan plan(fs::path(std::u8string(bytes.begin(), bytes.end())));
                if (plan.conflicts().empty()) {
                    save(plan);
                    savedMessage_ = "Saved image and metadata.";
                } else {
                    pendingSave_ = std::move(plan);
                    ImGui::OpenPopup("Replace existing files?");
                }
            } catch (const std::exception& error) {
                savedMessage_ = error.what();
            }
        }
        ImGui::EndDisabled();
        if (ImGui::BeginPopupModal("Replace existing files?", nullptr, ImGuiWindowFlags_AlwaysAutoResize)) {
            ImGui::TextUnformatted("Saving will replace these files:");
            for (const auto& file : pendingSave_->conflicts()) {
                const auto bytes=file.u8string();
                ImGui::TextUnformatted(reinterpret_cast<const char*>(bytes.c_str()));
                // The bundled font has limited glyph coverage. Keep non-ASCII
                // names distinguishable even when their glyphs look identical.
                const auto chars=file.generic_u32string();
                if (std::any_of(chars.begin(),chars.end(),[](char32_t c) { return c<32 || c>126; })) {
                    std::ostringstream escaped;
                    escaped<<std::hex;
                    for (char32_t c : chars) {
                        if (c<32 || c>126) escaped<<"\\u{"<<static_cast<unsigned>(c)<<"}";
                        else if (c==U'\\') escaped<<"\\\\";
                        else escaped<<static_cast<char>(c);
                    }
                    ImGui::TextWrapped("Unicode path: %s",escaped.str().c_str());
                }
            }
            const bool cancel=ImGui::Button("Cancel");
            ImGui::SetItemDefaultFocus();
            ImGui::SameLine();
            const bool replace=ImGui::Button("Replace listed files");
            if (cancel || replace) {
                savedMessage_="Save canceled.";
                try {
                    pendingSave_->confirmOverwrite(replace && !cancel,[this](const ExportPlan& plan) {
                        save(plan);
                        savedMessage_="Saved image and metadata.";
                    });
                } catch (const std::exception& error) { savedMessage_=error.what(); }
                pendingSave_.reset();
                ImGui::CloseCurrentPopup();
            }
            ImGui::EndPopup();
        }
        if (!savedMessage_.empty()) ImGui::TextWrapped("%s", savedMessage_.c_str());
        ImGui::PopItemWidth();
        ImGui::End();
    }

    void canvas(float sidebar, ImVec2 screen, const PointerEvent* testInput) {
        ImGui::SetNextWindowPos({sidebar, 0});
        ImGui::SetNextWindowSize({std::max(1.f, screen.x - sidebar), screen.y});
        ImGui::PushStyleVar(ImGuiStyleVar_WindowPadding, {0, 0});
        ImGui::PushStyleColor(ImGuiCol_WindowBg, {0.055f, 0.06f, 0.07f, 1});
        ImGui::Begin("CPU film", nullptr, panelFlags | ImGuiWindowFlags_NoScrollbar | ImGuiWindowFlags_NoScrollWithMouse);
        auto bounds = ImGui::GetContentRegionAvail();
        auto origin = ImGui::GetCursorScreenPos();
        float scale = std::min(bounds.x / settings.width, bounds.y / settings.height);
        ImVec2 size{settings.width * scale, settings.height * scale};
        if (size.x >= 1 && size.y >= 1) {
            ImVec2 p{origin.x + (bounds.x - size.x) / 2, origin.y + (bounds.y - size.y) / 2};
            ImGui::SetCursorScreenPos(p);
            ImGui::InvisibleButton("orbit canvas", size);
            auto& io = ImGui::GetIO();
            if (ImGui::IsItemActive() && ImGui::IsMouseDragging(ImGuiMouseButton_Left)
                && (io.MouseDelta.x || io.MouseDelta.y))
                orbit(io.MouseDelta.x, io.MouseDelta.y);
            if (ImGui::IsItemHovered() && io.MouseWheel) zoom(io.MouseWheel);
            if (testInput) {
                std::cerr << "input target=" << testInput->position.x << ',' << testInput->position.y
                          << " io=" << io.MousePos.x << ',' << io.MousePos.y << " canvas=" << p.x << ',' << p.y
                          << ".." << p.x+size.x << ',' << p.y+size.y << " hovered=" << ImGui::IsItemHovered()
                          << " active=" << ImGui::IsItemActive() << " down=" << io.MouseDown[0] << " wheel=" << io.MouseWheel
                          << " yaw=" << settings.yaw << " zoom=" << settings.zoom << '\n';
            }
            if (displayed) window_.image(*ImGui::GetWindowDrawList(), p, {p.x + size.x, p.y + size.y});
        }
        ImGui::End();
        ImGui::PopStyleColor();
        ImGui::PopStyleVar();
    }

    Window& window_;
    Renderer renderer_;
    bool suspended_{};
    float uploadedExposure_{};
    Clock::time_point nextUpload_{};
    std::string savedMessage_;
    std::optional<ExportPlan> pendingSave_;
    char outputPath_[512]{"pathtrace.png"};
    std::optional<fs::path> captureNext_;
};

template<class Predicate>
void waitUntil(Preview& preview, const char* action, Predicate done, double timeout = 15) {
    const auto start = Clock::now();
    do {
        preview.frame();
        if (done()) return;
    } while (Seconds(Clock::now() - start).count() < timeout);
    throw std::runtime_error(std::string("interactive validation timed out: ") + action);
}

void verifyInteraction(Window& window, Preview& preview, const fs::path& directory) {
    auto ready = [&] { return preview.visibleSpp() > 0 && preview.displayed->generation == preview.generation; };
    waitUntil(preview, "first Cornell pass", ready);
    const auto initial = preview.generation;
    auto pointerFrame = [&](float x, float y, bool down, float wheel = 0) {
        PointerEvent input{{x, y}, down, wheel};
        preview.frame(&input);
    };
    // Drive ImGui through the same ownership / hit-testing path as GLFW input.
    // The OS cursor stays under the owner's control.
    pointerFrame(640, 320, false);
    pointerFrame(640, 320, true);
    for (int i = 1; i <= 6; ++i) pointerFrame(640.f + 9*i, 320.f + 3*i, true);
    pointerFrame(694, 338, false);
    pointerFrame(694, 338, false, 1);
    // ImGui may consume a queued wheel on the frame after a position change.
    pointerFrame(694, 338, false);
    if (preview.settings.yaw == 0 || preview.settings.zoom == 1)
        throw std::runtime_error("canvas drag or scroll did not reach camera controls");
    const auto postOrbit = preview.generation;
    pointerFrame(16, 16, false);
    pointerFrame(16, 16, true);
    pointerFrame(33, 18, true);
    pointerFrame(33, 18, false, 1);
    pointerFrame(33, 18, false);
    if (preview.generation != postOrbit)
        throw std::runtime_error("sidebar input reached the camera");
    waitUntil(preview, "orbit / zoom", ready);
    if (preview.generation <= initial) throw std::runtime_error("orbit failed to restart accumulation");

    preview.pause(true);
    // A pass already in flight can still publish. Wait for the pass boundary.
    int lastSpp = -1;
    auto lastChange = Clock::now();
    waitUntil(preview, "pause settling", [&] {
        if (preview.visibleSpp() != lastSpp) {
            lastSpp = preview.visibleSpp();
            lastChange = Clock::now();
        }
        return Seconds(Clock::now() - lastChange).count() > 0.4;
    });
    const auto savedGeneration = preview.generation;
    const auto pausedFilm = preview.displayed;
    const auto uploadCount = preview.timing.uploads;
    preview.exposure = 1;
    preview.frame();
    if (preview.generation != savedGeneration || preview.visibleSpp() != lastSpp
        || preview.timing.uploads <= uploadCount || pausedFilm->film.display() != preview.displayed->film.display())
        throw std::runtime_error("exposure changed accumulation or failed to update the texture");
    preview.pause(false);
    waitUntil(preview, "resumed sampling", [&] { return preview.visibleSpp() > lastSpp; });

    preview.settings.integrator = Integrator::Nee;
    preview.restart();
    preview.settings.accel = Accel::Equal;
    preview.restart();
    preview.setScene("lab");
    waitUntil(preview, "lab", ready);
    preview.settings.width = 256;
    preview.settings.height = 192;
    preview.settings.integrator = Integrator::Mis;
    preview.settings.accel = Accel::Sah;
    preview.exposure = 0;
    preview.setScene("gallery");
    waitUntil(preview, "resized gallery film", [&] {
        return ready() && preview.displayed->film.width() == 256 && preview.displayed->film.height() == 192;
    });

    auto beforeMaterial=preview.generation;
    preview.setRoughness(0.45);
    if(preview.generation<=beforeMaterial || preview.visibleSpp()!=0)
        throw std::runtime_error("material change retained old accumulation");
    waitUntil(preview,"material edit",ready);
    glfwSetWindowSize(window.handle(), 823, 563);
    waitUntil(preview, "window resize", [&] {
        auto size = window.logicalSize();
        return size.width == 823 && size.height == 563 && window.framebuffer().drawable();
    });
    auto generationBeforeWindowChange = preview.generation;
    glfwIconifyWindow(window.handle());
    waitUntil(preview, "window iconification", [&] { return preview.suspended(); });
    glfwRestoreWindow(window.handle());
    waitUntil(preview, "window restored", [&] { return !preview.suspended() && ready(); });
    if (preview.generation != generationBeforeWindowChange)
        throw std::runtime_error("window restore discarded the fixed-size film");

    waitUntil(preview, "gallery samples", [&] { return preview.visibleSpp() >= 8; }, 30);
    preview.save(ExportPlan(directory / "viewer-save.png"));
    preview.capture(directory / "gallery-framebuffer.ppm");
    preview.frame();
    auto filmSeconds = preview.displayed->seconds;
    auto filmSpp = preview.visibleSpp();
    glfwSetWindowShouldClose(window.handle(), GLFW_TRUE);
    if (filmSpp >= preview.settings.spp) throw std::runtime_error("exit test reached a completed render");
    std::ofstream log;
    log.exceptions(std::ios::failbit | std::ios::badbit);
    log.open(directory / "interaction.json");
    auto& t = preview.timing;
    log << std::fixed << std::setprecision(4)
        << "{\"orbit_updates\":6,\"pause_spp\":" << lastSpp
        << ",\"exposure_kept_generation\":true,\"resumed\":true,\"scenes\":3,"
        << "\"material_reset\":true,\"window_resized\":true,\"iconified\":true,\"restored\":true,\"exit_in_flight\":true,"
        << "\"gallery_spp\":" << filmSpp << ",\"gallery_render_seconds\":" << filmSeconds
        << ",\"frames\":" << t.frames << ",\"uploads\":" << t.uploads
        << ",\"mean_display_conversion_ms\":" << t.conversionMs / t.uploads
        << ",\"mean_texture_upload_submit_ms\":" << t.uploadMs / t.uploads
        << ",\"mean_draw_submit_ms\":" << t.submitMs / t.frames
        << ",\"mean_swap_wall_ms\":" << t.swapMs / t.frames << "}\n";
    log.close();
}

} // namespace

void interactive(Window& window, const std::filesystem::path* validationDirectory) {
    Preview preview(window, validationDirectory != nullptr);
    if (validationDirectory) verifyInteraction(window, preview, *validationDirectory);
    else while (!glfwWindowShouldClose(window.handle())) preview.frame();
    // Renderer destruction cancels its generation and joins workers before Window is destroyed.
}

} // namespace pt::viewer
