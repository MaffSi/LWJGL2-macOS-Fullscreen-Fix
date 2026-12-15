/*
 * lwjgl2_macos_fix.m
 *
 * Dynamic patch for LWJGL 2.9.4 on modern macOS (10.14+ through macOS 26.x).
 *
 * Fixes two root causes of broken/black/white F11 fullscreen in LWJGL 2:
 *  1. Replaces the deprecated/broken -[NSView enterFullScreenMode:withOptions:]
 *     and -[NSView exitFullScreenModeWithOptions:] calls on MacOSXOpenGLView
 *     with a modern borderless fullscreen NSWindow + NSApplicationPresentationOptions.
 *  2. Dispatches -[NSOpenGLContext setView:], -[NSOpenGLContext update], and
 *     -[NSOpenGLContext clearDrawable] synchronously onto the AppKit main thread
 *     (in NSRunLoopCommonModes) to eliminate CoreAnimation / OpenGL drawable races.
 *
 * Build:
 *   clang -shared -fPIC -fno-objc-arc -O2 -Wall -Wno-deprecated-declarations \
 *         -framework Cocoa -framework OpenGL \
 *         lwjgl2_macos_fix.m -o lwjgl2_macos_fix.dylib
 */

#import <Cocoa/Cocoa.h>
#import <OpenGL/OpenGL.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <stdio.h>
#include <string.h>

static NSWindow *g_fsWindow = nil;
static BOOL g_patchedKeyableWindow = NO;

/* Original IMPs */
static void (*orig_glSetView)(id, SEL, NSView *) = NULL;
static void (*orig_glUpdate)(id, SEL) = NULL;
static void (*orig_glClearDrawable)(id, SEL) = NULL;

static BOOL (*orig_enterFS)(id, SEL, NSScreen *, NSDictionary *) = NULL;
static void (*orig_exitFS)(id, SEL, NSDictionary *) = NULL;
static BOOL (*orig_isInFS)(id, SEL) = NULL;

static NSRect (*orig_constrainFrame)(id, SEL, NSRect, NSScreen *) = NULL;
static void (*orig_setCollectionBehavior)(id, SEL, NSWindowCollectionBehavior) = NULL;

/* Main-thread synchronous runner that works across all runloop modes (incl. resize/tracking) */
@interface LWJGLFixMainRunner : NSObject
+ (void)runSync:(void (^)(void))block;
@end

@implementation LWJGLFixMainRunner
+ (void)_invokeBlock:(void (^)(void))block {
    if (block != nil) {
        block();
    }
}

+ (void)runSync:(void (^)(void))block {
    if ([NSThread isMainThread]) {
        block();
    } else {
        void (^copied)(void) = [block copy];
        [self performSelectorOnMainThread:@selector(_invokeBlock:)
                               withObject:copied
                            waitUntilDone:YES
                                    modes:[NSArray arrayWithObject:NSRunLoopCommonModes]];
        [copied release];
    }
}
@end

/* --- MacOSXKeyableWindow helpers --- */

static BOOL fixed_canBecomeMainWindow(id self, SEL _cmd) {
    return YES;
}

static NSRect fixed_constrainFrameRect(id self, SEL _cmd, NSRect frameRect, NSScreen *screen) {
    if (self == g_fsWindow) {
        return frameRect;
    }
    if (orig_constrainFrame != NULL) {
        return orig_constrainFrame(self, _cmd, frameRect, screen);
    }
    return frameRect;
}

static void fixed_setCollectionBehavior(id self, SEL _cmd, NSWindowCollectionBehavior behavior) {
    if (self == g_fsWindow) {
        /* Strip FullScreenPrimary (1 << 7) on our borderless fullscreen window */
        behavior &= ~(NSWindowCollectionBehavior)(1UL << 7);
    }
    if (orig_setCollectionBehavior != NULL) {
        orig_setCollectionBehavior(self, _cmd, behavior);
    }
}

static void ensureKeyableWindowPatched(Class winClass) {
    if (g_patchedKeyableWindow || winClass == Nil) {
        return;
    }
    g_patchedKeyableWindow = YES;

    class_addMethod(winClass,
                    @selector(canBecomeMainWindow),
                    (IMP)fixed_canBecomeMainWindow,
                    "c@:");

    Method mConstrain = class_getInstanceMethod(winClass, @selector(constrainFrameRect:toScreen:));
    if (mConstrain != NULL) {
        orig_constrainFrame = (NSRect (*)(id, SEL, NSRect, NSScreen *))method_getImplementation(mConstrain);
        class_replaceMethod(winClass,
                            @selector(constrainFrameRect:toScreen:),
                            (IMP)fixed_constrainFrameRect,
                            method_getTypeEncoding(mConstrain));
    }

    Method mBehavior = class_getInstanceMethod(winClass, @selector(setCollectionBehavior:));
    if (mBehavior != NULL) {
        orig_setCollectionBehavior = (void (*)(id, SEL, NSWindowCollectionBehavior))method_getImplementation(mBehavior);
        class_replaceMethod(winClass,
                            @selector(setCollectionBehavior:),
                            (IMP)fixed_setCollectionBehavior,
                            method_getTypeEncoding(mBehavior));
    }
}

/* --- NSOpenGLContext hooks --- */

static void fixed_glSetView(id self, SEL _cmd, NSView *view) {
    [LWJGLFixMainRunner runSync:^{
        if (orig_glSetView != NULL) {
            orig_glSetView(self, _cmd, view);
        }
        if (view != nil && orig_glUpdate != NULL) {
            orig_glUpdate(self, @selector(update));
        }
    }];
}

static void fixed_glUpdate(id self, SEL _cmd) {
    [LWJGLFixMainRunner runSync:^{
        if (orig_glUpdate != NULL) {
            orig_glUpdate(self, _cmd);
        }
    }];
}

static void fixed_glClearDrawable(id self, SEL _cmd) {
    [LWJGLFixMainRunner runSync:^{
        if (orig_glClearDrawable != NULL) {
            orig_glClearDrawable(self, _cmd);
        }
    }];
}

/* --- NSView fullscreen hooks (scoped strictly to MacOSXOpenGLView) --- */

static BOOL isLWJGLOpenGLView(id obj) {
    if (obj == nil) return NO;
    const char *name = class_getName([obj class]);
    return (name != NULL && strcmp(name, "MacOSXOpenGLView") == 0);
}

static BOOL fixed_enterFullScreenMode(id self, SEL _cmd, NSScreen *screen, NSDictionary *options) {
    if (!isLWJGLOpenGLView(self)) {
        return orig_enterFS ? orig_enterFS(self, _cmd, screen, options) : NO;
    }

    __block BOOL result = NO;
    [LWJGLFixMainRunner runSync:^{
        /* Clean up any previous borderless fullscreen window */
        if (g_fsWindow != nil) {
            NSWindow *oldWin = g_fsWindow;
            g_fsWindow = nil;
            [oldWin setDelegate:nil];
            [oldWin orderOut:nil];
            [oldWin close];
            [oldWin release];
        }

        NSScreen *targetScreen = (screen != nil) ? screen : [NSScreen mainScreen];
        NSRect screenFrame = [targetScreen frame];
        NSSize reqSize = [(NSView *)self frame].size;

        /* Avoid Retina 2x / kCGLCESurfaceBackingSize conflicts with legacy OpenGL viewport */
        if ([self respondsToSelector:@selector(setWantsBestResolutionOpenGLSurface:)]) {
            [(NSView *)self setWantsBestResolutionOpenGLSurface:NO];
        }

        NSOpenGLContext *ctx = nil;
        if ([self respondsToSelector:@selector(openGLContext)]) {
            ctx = ((NSOpenGLContext *(*)(id, SEL))objc_msgSend)(self, @selector(openGLContext));
        }
        if (ctx != nil) {
            CGLContextObj cgctx = (CGLContextObj)[ctx CGLContextObj];
            if (cgctx != NULL) {
                if ((int)reqSize.width == (int)screenFrame.size.width &&
                    (int)reqSize.height == (int)screenFrame.size.height) {
                    CGLDisable(cgctx, kCGLCESurfaceBackingSize);
                }
            }
        }

        /* Hide Dock and Menu Bar BEFORE creating the borderless window */
        [NSApp setPresentationOptions:(NSApplicationPresentationHideDock |
                                       NSApplicationPresentationHideMenuBar)];

        Class winClass = NSClassFromString(@"MacOSXKeyableWindow");
        if (winClass == Nil) {
            winClass = [NSWindow class];
        } else {
            ensureKeyableWindowPatched(winClass);
        }

        NSWindow *win = [[winClass alloc] initWithContentRect:screenFrame
                                                    styleMask:NSWindowStyleMaskBorderless
                                                      backing:NSBackingStoreBuffered
                                                        defer:NO];
        [win setReleasedWhenClosed:NO];
        [win setLevel:NSNormalWindowLevel];
        [win setOpaque:YES];
        [win setBackgroundColor:[NSColor blackColor]];
        [win setHidesOnDeactivate:NO];
        [win setAcceptsMouseMovedEvents:YES];

        g_fsWindow = win;

        [(NSView *)self setFrame:NSMakeRect(0.0, 0.0, screenFrame.size.width, screenFrame.size.height)];
        [win setContentView:(NSView *)self];
        [win setContentView:(NSView *)self];
        [win setDelegate:(id<NSWindowDelegate>)self];
        [win setFrame:screenFrame display:YES];

        [win makeFirstResponder:(NSView *)self];
        [win setInitialFirstResponder:(NSView *)self];
        [win makeKeyAndOrderFront:nil];
        [NSApp activateIgnoringOtherApps:YES];

        if (ctx != nil && orig_glSetView != NULL) {
            orig_glSetView(ctx, @selector(setView:), (NSView *)self);
            if (orig_glUpdate != NULL) {
                orig_glUpdate(ctx, @selector(update));
            }
        }

        result = YES;
    }];

    return result;
}

static void fixed_exitFullScreenMode(id self, SEL _cmd, NSDictionary *options) {
    if (!isLWJGLOpenGLView(self)) {
        if (orig_exitFS != NULL) {
            orig_exitFS(self, _cmd, options);
        }
        return;
    }

    [LWJGLFixMainRunner runSync:^{
        [NSApp setPresentationOptions:NSApplicationPresentationDefault];

        NSWindow *win = g_fsWindow;
        if (win == nil) {
            win = [(NSView *)self window];
        }
        BOOL ownsWin = (win != nil && win == g_fsWindow);
        g_fsWindow = nil;

        if (win != nil) {
            if ([win delegate] == (id)self) {
                [win setDelegate:nil];
            }
            [(NSView *)self removeFromSuperviewWithoutNeedingDisplay];
            [win orderOut:nil];
            [win close];
            if (ownsWin) {
                [win release];
            }
        }
    }];
}

static BOOL fixed_isInFullScreenMode(id self, SEL _cmd) {
    if (isLWJGLOpenGLView(self)) {
        return (g_fsWindow != nil && [(NSView *)self window] == g_fsWindow) ? YES : NO;
    }
    return orig_isInFS ? orig_isInFS(self, _cmd) : NO;
}

/* --- Constructor: install swizzles at library load --- */

__attribute__((constructor))
static void lwjgl2_macos_fix_init(void) {
    /* 1. Swizzle NSOpenGLContext */
    Class glCtxClass = [NSOpenGLContext class];
    if (glCtxClass != Nil) {
        Method mSetView = class_getInstanceMethod(glCtxClass, @selector(setView:));
        if (mSetView != NULL) {
            orig_glSetView = (void (*)(id, SEL, NSView *))method_getImplementation(mSetView);
            method_setImplementation(mSetView, (IMP)fixed_glSetView);
        }

        Method mUpdate = class_getInstanceMethod(glCtxClass, @selector(update));
        if (mUpdate != NULL) {
            orig_glUpdate = (void (*)(id, SEL))method_getImplementation(mUpdate);
            method_setImplementation(mUpdate, (IMP)fixed_glUpdate);
        }

        Method mClear = class_getInstanceMethod(glCtxClass, @selector(clearDrawable));
        if (mClear != NULL) {
            orig_glClearDrawable = (void (*)(id, SEL))method_getImplementation(mClear);
            method_setImplementation(mClear, (IMP)fixed_glClearDrawable);
        }
    }

    /* 2. Swizzle NSView fullscreen methods (guarded for MacOSXOpenGLView) */
    Class viewClass = [NSView class];
    if (viewClass != Nil) {
        Method mEnter = class_getInstanceMethod(viewClass, @selector(enterFullScreenMode:withOptions:));
        if (mEnter != NULL) {
            orig_enterFS = (BOOL (*)(id, SEL, NSScreen *, NSDictionary *))method_getImplementation(mEnter);
            method_setImplementation(mEnter, (IMP)fixed_enterFullScreenMode);
        }

        Method mExit = class_getInstanceMethod(viewClass, @selector(exitFullScreenModeWithOptions:));
        if (mExit != NULL) {
            orig_exitFS = (void (*)(id, SEL, NSDictionary *))method_getImplementation(mExit);
            method_setImplementation(mExit, (IMP)fixed_exitFullScreenMode);
        }

        Method mIsIn = class_getInstanceMethod(viewClass, @selector(isInFullScreenMode));
        if (mIsIn != NULL) {
            orig_isInFS = (BOOL (*)(id, SEL))method_getImplementation(mIsIn);
            method_setImplementation(mIsIn, (IMP)fixed_isInFullScreenMode);
        }
    }

    fprintf(stderr, "[LWJGL2-macOS-Fix] Patch ativo (borderless fullscreen + NSOpenGLContext main-thread sync)\n");
    fflush(stderr);
}
