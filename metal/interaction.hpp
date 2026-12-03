#pragma once
#import <AppKit/AppKit.h>
#include "pt/render.hpp"
#include <functional>

namespace pt::metal {

struct InteractionActions {
    std::function<void(const std::string&)> scene;
    std::function<void(Integrator)> estimator;
    std::function<void(Accel)> accel;
    std::function<void(double)> roughness, exposure;
    std::function<void()> pause, reset, save;
};

// Call on the AppKit main thread. The owner drives the camera through its MTKView.
NSPanel* make_controls(NSWindow* owner, const RenderSettings&, double exposure, InteractionActions);
void update_controls(NSPanel*, const RenderSettings&, double exposure, bool paused, NSString* status);
void close_controls(NSPanel*);
void choose_export(NSWindow* owner, std::function<void(const ExportPlan&)> callback);

} // namespace pt::metal
