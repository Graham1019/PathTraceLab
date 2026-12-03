#pragma once
#import <MetalKit/MetalKit.h>

// Call on the main thread with bytes from a completed BGRA8 drawable.
// A positive presentation timestamp for this exact drawable permits corroboration
// using its complete window surface. Otherwise only uncovered reference samples
// from the before/after WindowServer snapshots can establish presentation.
NSDictionary* verify_composited_window(MTKView* view, NSURL* evidenceDir,
                                       id<MTLBuffer> drawableBytes, NSUInteger stride,
                                       NSUInteger width, NSUInteger height, bool presented = false);
