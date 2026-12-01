#pragma once
#import <MetalKit/MetalKit.h>

// Call on the main thread with bytes from a completed BGRA8 drawable.
NSDictionary* verify_composited_window(MTKView* view, NSURL* evidenceDir,
                                       id<MTLBuffer> drawableBytes, NSUInteger stride,
                                       NSUInteger width, NSUInteger height);
