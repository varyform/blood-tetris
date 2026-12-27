// The parts of the game that need the operating system: a window, a Metal renderer that draws the
// instances it is given, key events, and an audio mixer that plays the samples it is given.
// All rules, motion and sound synthesis are in the .blood files.
#import <AVFoundation/AVFoundation.h>
#import <AppKit/AppKit.h>
#import <CoreText/CoreText.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <stdatomic.h>
#include <stdint.h>

static const char SHADERS[] = {
#embed "shaders.metal.inc"
    , 0};

enum { UNIFORM_FLOATS = 48, INST_FLOATS = 16, MAX_INSTS = 12000, FRAMES = 3, MIPS = 6 };
enum { EV_CLOSE = 0x10000, EV_BLUR = 0x10001, KEY_DOWN = 0x100 };

// ---- window and keys ----

static uint32_t events[256];
static uint32_t event_count;
static void push_event(uint32_t e) {
    if (event_count < 256) events[event_count++] = e;
}

@interface TTDelegate : NSObject <NSApplicationDelegate, NSWindowDelegate>
@end
@implementation TTDelegate
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)app {
    (void)app;
    push_event(EV_CLOSE); // the game loop saves and leaves by itself
    return NSTerminateCancel;
}
- (BOOL)windowShouldClose:(NSWindow *)w {
    (void)w;
    push_event(EV_CLOSE);
    return NO;
}
- (void)windowDidResignKey:(NSNotification *)n {
    (void)n;
    push_event(EV_BLUR);
}
@end

@interface TTView : NSView
@end
@implementation TTView
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)wantsUpdateLayer { return YES; }
- (CALayer *)makeBackingLayer { return [CAMetalLayer layer]; }
- (void)keyDown:(NSEvent *)e {
    if (!e.isARepeat && !(e.modifierFlags & NSEventModifierFlagCommand)) push_event(e.keyCode | KEY_DOWN);
}
- (void)keyUp:(NSEvent *)e { push_event(e.keyCode); }
- (void)flagsChanged:(NSEvent *)e {
    if (e.keyCode == 56 || e.keyCode == 60)
        push_event(e.keyCode | ((e.modifierFlags & NSEventModifierFlagShift) ? KEY_DOWN : 0));
}
@end

static NSWindow *window;
static TTView *view;
static TTDelegate *delegate;
static bool hidden;

// ---- renderer ----

static id<MTLDevice> device;
static id<MTLCommandQueue> queue;
static CAMetalLayer *layer;
static id<MTLRenderPipelineState> p_sky, p_backdrop, p_shape, p_bright, p_down, p_up, p_final;
static id<MTLBuffer> uniform_buf[FRAMES], inst_buf[FRAMES];
static dispatch_semaphore_t in_flight;
static uint32_t frame_index;
static id<MTLTexture> t_sky, t_scene, t_bloom[MIPS], t_glyphs, t_probe;
static NSUInteger tex_w, tex_h;
static float advances[96];

static id<MTLRenderPipelineState> pipeline(id<MTLLibrary> lib, NSString *vs, NSString *fs, MTLPixelFormat fmt, int blend) {
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [lib newFunctionWithName:vs];
    d.fragmentFunction = [lib newFunctionWithName:fs];
    MTLRenderPipelineColorAttachmentDescriptor *c = d.colorAttachments[0];
    c.pixelFormat = fmt;
    if (blend) {
        c.blendingEnabled = YES;
        c.sourceRGBBlendFactor = c.sourceAlphaBlendFactor = MTLBlendFactorOne;
        c.destinationRGBBlendFactor = c.destinationAlphaBlendFactor =
            blend == 1 ? MTLBlendFactorOneMinusSourceAlpha : MTLBlendFactorOne;
    }
    NSError *err = nil;
    id<MTLRenderPipelineState> p = [device newRenderPipelineStateWithDescriptor:d error:&err];
    if (!p) NSLog(@"tetris: pipeline %@: %@", fs, err);
    return p;
}

static id<MTLTexture> target(NSUInteger w, NSUInteger h, MTLPixelFormat fmt, bool readable) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:MAX(w, 1u) height:MAX(h, 1u) mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    d.storageMode = readable ? MTLStorageModeShared : MTLStorageModePrivate;
    return [device newTextureWithDescriptor:d];
}

// Printable ASCII in a 16 x 6 grid of 96 x 128 px cells: 80 px type, pen at x = 8, baseline 36 px up.
static void make_glyphs(void) {
    const size_t cw = 96, ch = 128, w = cw * 16, h = ch * 6;
    uint8_t *px = calloc(w, h);
    CGColorSpaceRef gray = CGColorSpaceCreateDeviceGray();
    CGContextRef ctx = CGBitmapContextCreate(px, w, h, 8, w, gray, (CGBitmapInfo)kCGImageAlphaNone);
    CGColorSpaceRelease(gray);
    NSFont *font = [NSFont systemFontOfSize:80 weight:NSFontWeightBold];
    NSFontDescriptor *round = [font.fontDescriptor fontDescriptorWithDesign:NSFontDescriptorSystemDesignRounded];
    round = [round fontDescriptorByAddingAttributes:@{
        NSFontFeatureSettingsAttribute : @[ @{NSFontFeatureTypeIdentifierKey : @(kNumberSpacingType), NSFontFeatureSelectorIdentifierKey : @(kMonospacedNumbersSelector)} ]
    }];
    NSFont *f = [NSFont fontWithDescriptor:round size:80] ?: font;
    CGContextSetGrayFillColor(ctx, 1, 1);
    for (int i = 0; i < 95; i++) {
        NSString *s = [NSString stringWithFormat:@"%c", 32 + i];
        NSAttributedString *a = [[NSAttributedString alloc] initWithString:s attributes:@{NSFontAttributeName : f, NSForegroundColorAttributeName : NSColor.whiteColor}];
        CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)a);
        advances[i] = (float)(CTLineGetTypographicBounds(line, NULL, NULL, NULL) / 80.0);
        CGContextSetTextPosition(ctx, (i % 16) * cw + 8, h - (i / 16 + 1) * ch + 36);
        CTLineDraw(line, ctx);
        CFRelease(line);
    }
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:w height:h mipmapped:YES];
    d.mipmapLevelCount = 5;
    t_glyphs = [device newTextureWithDescriptor:d];
    [t_glyphs replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:px bytesPerRow:w];
    CGContextRelease(ctx);
    free(px);
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
    [e generateMipmapsForTexture:t_glyphs];
    [e endEncoding];
    [cb commit];
}

static void make_targets(NSUInteger w, NSUInteger h) {
    if (w == tex_w && h == tex_h) return;
    tex_w = w;
    tex_h = h;
    t_sky = target(w / 2, h / 2, MTLPixelFormatRGBA16Float, false);
    t_scene = target(w, h, MTLPixelFormatRGBA16Float, false);
    for (int i = 0; i < MIPS; i++) t_bloom[i] = target(w >> (i + 1), h >> (i + 1), MTLPixelFormatRGBA16Float, false);
    if (hidden) t_probe = target(w, h, MTLPixelFormatRGBA16Float, true);
}

/// Opens the window. Returns 0, or a number that says which step failed.
int32_t tt_open(float w, float h, int32_t is_hidden) {
    @autoreleasepool {
        hidden = is_hidden != 0;
        [NSApplication sharedApplication];
        delegate = [TTDelegate new];
        NSApp.delegate = delegate;
        [NSApp setActivationPolicy:hidden ? NSApplicationActivationPolicyProhibited : NSApplicationActivationPolicyRegular];

        NSMenu *bar = [NSMenu new], *menu = [NSMenu new];
        NSMenuItem *item = [NSMenuItem new];
        [bar addItem:item];
        [menu addItemWithTitle:@"Quit Tetris" action:@selector(terminate:) keyEquivalent:@"q"];
        item.submenu = menu;
        NSApp.mainMenu = bar;

        device = MTLCreateSystemDefaultDevice();
        if (!device) return 1;
        queue = [device newCommandQueue];
        window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, w, h)
                                             styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable | NSWindowStyleMaskFullSizeContentView
                                               backing:NSBackingStoreBuffered
                                                 defer:NO];
        window.title = @"Tetris";
        window.titlebarAppearsTransparent = YES;
        window.titleVisibility = NSWindowTitleHidden;
        window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
        window.backgroundColor = NSColor.blackColor;
        window.releasedWhenClosed = NO;
        window.collectionBehavior = NSWindowCollectionBehaviorFullScreenPrimary;
        window.contentMinSize = NSMakeSize(480, 480);
        window.delegate = delegate;
        view = [[TTView alloc] initWithFrame:NSMakeRect(0, 0, w, h)];
        view.wantsLayer = YES;
        window.contentView = view;
        layer = (CAMetalLayer *)view.layer;
        layer.device = device;
        // Linear light where 1 is SDR white. Larger values reach the display if it has the headroom.
        layer.pixelFormat = MTLPixelFormatRGBA16Float;
        CGColorSpaceRef p3 = CGColorSpaceCreateWithName(kCGColorSpaceExtendedLinearDisplayP3);
        layer.colorspace = p3;
        CGColorSpaceRelease(p3);
        layer.wantsExtendedDynamicRangeContent = YES;
        layer.framebufferOnly = YES;
        layer.maximumDrawableCount = 3;

        NSError *err = nil;
        id<MTLLibrary> lib = [device newLibraryWithSource:@(SHADERS) options:nil error:&err];
        if (!lib) {
            NSLog(@"tetris: shaders: %@", err);
            return 2;
        }
        const MTLPixelFormat hdr = MTLPixelFormatRGBA16Float;
        p_sky = pipeline(lib, @"full_vs", @"sky_fs", hdr, 0);
        p_backdrop = pipeline(lib, @"full_vs", @"backdrop_fs", hdr, 0);
        p_shape = pipeline(lib, @"shape_vs", @"shape_fs", hdr, 1);
        p_bright = pipeline(lib, @"full_vs", @"bright_fs", hdr, 0);
        p_down = pipeline(lib, @"full_vs", @"down_fs", hdr, 0);
        p_up = pipeline(lib, @"full_vs", @"up_fs", hdr, 2);
        p_final = pipeline(lib, @"full_vs", @"final_fs", hdr, 0);
        if (!p_sky || !p_backdrop || !p_shape || !p_bright || !p_down || !p_up || !p_final) return 3;
        for (int i = 0; i < FRAMES; i++) {
            uniform_buf[i] = [device newBufferWithLength:UNIFORM_FLOATS * 4 options:MTLResourceStorageModeShared];
            inst_buf[i] = [device newBufferWithLength:MAX_INSTS * INST_FLOATS * 4 options:MTLResourceStorageModeShared];
        }
        in_flight = dispatch_semaphore_create(FRAMES);
        make_glyphs();
        [NSApp finishLaunching];
        if (!hidden) {
            [window center];
            [window makeKeyAndOrderFront:nil];
            [window makeFirstResponder:view];
            [NSApp activateIgnoringOtherApps:YES];
        }
        return 0;
    }
}

/// Copies the key and window events since the last call into `out` and returns how many there were.
uint32_t tt_poll(uint32_t *out, size_t cap) {
    @autoreleasepool {
        for (NSEvent *e; (e = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:nil inMode:NSDefaultRunLoopMode dequeue:YES]);) [NSApp sendEvent:e];
        uint32_t n = (uint32_t)MIN((size_t)event_count, cap);
        memcpy(out, events, n * sizeof *out);
        event_count = 0;
        return n;
    }
}

/// Writes the drawable's width and height in pixels.
void tt_size(float *out, size_t n) {
    if (n < 2) return;
    double s = hidden ? 1.0 : window.backingScaleFactor;
    out[0] = (float)MAX(1.0, view.bounds.size.width * s);
    out[1] = (float)MAX(1.0, view.bounds.size.height * s);
}

void tt_advances(float *out, size_t n) { memcpy(out, advances, MIN(n, (size_t)95) * sizeof *out); }

void tt_fullscreen(void) {
    if (!hidden) [window toggleFullScreen:nil];
}

/// Asks the system for extended range, or gives it back.
void tt_hdr(int32_t on) { layer.wantsExtendedDynamicRangeContent = on != 0; }

/// How bright the window's display can go right now, where 1 is SDR white. It changes with the
/// brightness setting, the display's temperature, and the display the window is on.
float tt_headroom(void) {
    if (hidden || !window.screen) return 1;
    return (float)MAX(1.0, window.screen.maximumExtendedDynamicRangeColorComponentValue);
}

static id<MTLRenderCommandEncoder> pass(id<MTLCommandBuffer> cb, id<MTLTexture> to, id<MTLRenderPipelineState> p, bool keep) {
    MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor new];
    d.colorAttachments[0].texture = to;
    d.colorAttachments[0].loadAction = keep ? MTLLoadActionLoad : MTLLoadActionDontCare;
    d.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:d];
    [e setRenderPipelineState:p];
    return e;
}

static void full(id<MTLCommandBuffer> cb, id<MTLTexture> to, id<MTLRenderPipelineState> p, id<MTLTexture> from, bool keep) {
    id<MTLRenderCommandEncoder> e = pass(cb, to, p, keep);
    if (from) [e setFragmentTexture:from atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
}

/// Draws one frame. Waits for the display, which is what paces the game loop.
void tt_frame(const float *uniforms, size_t uniform_count, const float *insts, size_t inst_count) {
    @autoreleasepool {
        if (uniform_count != UNIFORM_FLOATS) return;
        if (!hidden && !(window.occlusionState & NSWindowOcclusionStateVisible)) {
            [NSThread sleepForTimeInterval:1.0 / 60.0];
            return;
        }
        NSUInteger w = (NSUInteger)uniforms[0], h = (NSUInteger)uniforms[1];
        make_targets(w, h);
        dispatch_semaphore_wait(in_flight, DISPATCH_TIME_FOREVER);
        frame_index = (frame_index + 1) % FRAMES;
        id<MTLBuffer> ub = uniform_buf[frame_index], ib = inst_buf[frame_index];
        NSUInteger count = MIN(inst_count, (size_t)MAX_INSTS);
        memcpy(ub.contents, uniforms, UNIFORM_FLOATS * 4);
        memcpy(ib.contents, insts, count * INST_FLOATS * 4);

        id<MTLCommandBuffer> cb = [queue commandBuffer];
        dispatch_semaphore_t sem = in_flight;
        [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
            if (done.error) NSLog(@"tetris: frame: %@", done.error);
            dispatch_semaphore_signal(sem);
        }];

        id<MTLRenderCommandEncoder> e = pass(cb, t_sky, p_sky, false);
        [e setFragmentBuffer:ub offset:0 atIndex:0];
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [e endEncoding];

        e = pass(cb, t_scene, p_backdrop, false);
        [e setFragmentBuffer:ub offset:0 atIndex:0];
        [e setFragmentTexture:t_sky atIndex:0];
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        if (count) {
            [e setRenderPipelineState:p_shape];
            [e setVertexBuffer:ub offset:0 atIndex:0];
            [e setVertexBuffer:ib offset:0 atIndex:1];
            [e setFragmentTexture:t_glyphs atIndex:1];
            [e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4 instanceCount:count];
        }
        [e endEncoding];

        full(cb, t_bloom[0], p_bright, t_scene, false);
        for (int i = 1; i < MIPS; i++) full(cb, t_bloom[i], p_down, t_bloom[i - 1], false);
        for (int i = MIPS - 1; i > 0; i--) full(cb, t_bloom[i - 1], p_up, t_bloom[i], true);

        id<CAMetalDrawable> drawable = nil;
        id<MTLTexture> to = t_probe;
        if (!hidden) {
            CGSize size = CGSizeMake(w, h);
            if (!CGSizeEqualToSize(layer.drawableSize, size)) layer.drawableSize = size;
            layer.contentsScale = window.backingScaleFactor;
            drawable = [layer nextDrawable];
            to = drawable.texture;
        }
        if (to) {
            e = pass(cb, to, p_final, false);
            [e setFragmentBuffer:ub offset:0 atIndex:0];
            [e setFragmentTexture:t_scene atIndex:0];
            [e setFragmentTexture:t_bloom[0] atIndex:1];
            [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [e endEncoding];
        }
        if (drawable) [cb presentDrawable:drawable];
        [cb commit];
        if (hidden) [cb waitUntilCompleted];
    }
}

// The sRGB curve, carried on past 1.
static float encode(float x) { return x <= 0.0031308f ? 12.92f * MAX(x, 0.0f) : 1.055f * powf(x, 1 / 2.4f) - 0.055f; }

/// Mean sRGB-encoded r, g, b of a rectangle of the last hidden frame, for the self-test. 1 is SDR white.
void tt_probe(uint32_t x, uint32_t y, uint32_t w, uint32_t h, float *out, size_t n) {
    if (!t_probe || n < 3 || !w || !h || x + w > tex_w || y + h > tex_h) return;
    __fp16 *px = malloc((size_t)w * h * 8);
    [t_probe getBytes:px bytesPerRow:w * 8 fromRegion:MTLRegionMake2D(x, y, w, h) mipmapLevel:0];
    double sum[3] = {0};
    for (size_t i = 0; i < (size_t)w * h; i++)
        for (int c = 0; c < 3; c++) sum[c] += encode(px[i * 4 + c]);
    for (int c = 0; c < 3; c++) out[c] = (float)(sum[c] / ((double)w * h));
    free(px);
}

/// Writes the last hidden frame to a PNG file. Returns 0 on success.
int32_t tt_shot(const char *path, size_t len) {
    @autoreleasepool {
        if (!t_probe) return 1;
        NSMutableData *light = [NSMutableData dataWithLength:tex_w * tex_h * 8], *px = [NSMutableData dataWithLength:tex_w * tex_h * 4];
        [t_probe getBytes:light.mutableBytes bytesPerRow:tex_w * 8 fromRegion:MTLRegionMake2D(0, 0, tex_w, tex_h) mipmapLevel:0];
        const __fp16 *from = light.bytes;
        uint8_t *to = px.mutableBytes;
        for (size_t i = 0; i < tex_w * tex_h * 4; i++) to[i] = (uint8_t)(MIN(encode(from[i]), 1.0f) * 255.0f + 0.5f);
        NSString *name = [[NSString alloc] initWithBytes:path length:len encoding:NSUTF8StringEncoding];
        CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef ctx = CGBitmapContextCreate(px.mutableBytes, tex_w, tex_h, 8, tex_w * 4, srgb,
                                                 (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
        CGImageRef img = CGBitmapContextCreateImage(ctx);
        NSData *png = [[[NSBitmapImageRep alloc] initWithCGImage:img] representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        CGImageRelease(img);
        CGContextRelease(ctx);
        CGColorSpaceRelease(srgb);
        return [png writeToFile:name atomically:YES] ? 0 : 2;
    }
}

// ---- audio ----
// The game thread hands the audio thread commands through a single-writer ring; the audio thread
// owns the voices. Sample memory is written before the command that first uses it.

enum { MAX_SAMPLES = 32, VOICES = 40, MAX_STEMS = 4, RING = 256 };
typedef struct { float *data; uint32_t frames; } Sample;
typedef struct { const Sample *s; double pos; float rate, l, r; } Voice;
typedef struct { uint32_t id; float rate, l, r; } Command;

static Sample samples[MAX_SAMPLES];
static int16_t *stems[MAX_STEMS];
static uint32_t stem_frames;
static Voice voices[VOICES];
static Command ring[RING];
static _Atomic uint32_t ring_head, ring_tail;
static _Atomic bool music_on, music_restart;
static _Atomic uint32_t music_pos;
static _Atomic float want_gain[MAX_STEMS], want_cutoff = 18000, want_master = 1;
static float gain_now[MAX_STEMS], cutoff_now = 18000, master_now = 0, lp[4];
static AVAudioEngine *engine;
static AVAudioSourceNode *source;

static void mix(float *left, float *right, uint32_t n) {
    uint32_t tail = atomic_load_explicit(&ring_tail, memory_order_relaxed);
    const uint32_t head = atomic_load_explicit(&ring_head, memory_order_acquire);
    for (; tail != head; tail++) {
        Command c = ring[tail % RING];
        int slot = 0;
        for (int i = 0; i < VOICES; i++) {
            if (!voices[i].s) { slot = i; break; }
            if (voices[i].pos > voices[slot].pos) slot = i; // full: steal the oldest
        }
        voices[slot] = (Voice){&samples[c.id], 0, c.rate, c.l, c.r};
    }
    atomic_store_explicit(&ring_tail, tail, memory_order_release);

    float goal[MAX_STEMS];
    for (int s = 0; s < MAX_STEMS; s++) goal[s] = atomic_load(&want_gain[s]);
    const float cutoff = atomic_load(&want_cutoff), master = atomic_load(&want_master);
    const bool playing = atomic_load(&music_on);
    uint32_t pos = atomic_load(&music_pos);
    if (atomic_exchange(&music_restart, false)) pos = 0;
    for (uint32_t i = 0; i < n; i++) {
        float ml = 0, mr = 0;
        if (playing) {
            for (int s = 0; s < MAX_STEMS; s++) {
                gain_now[s] += (goal[s] - gain_now[s]) * 0.00008f;
                float g = gain_now[s] / 32767.0f;
                ml += stems[s][pos * 2] * g;
                mr += stems[s][pos * 2 + 1] * g;
            }
            if (++pos >= stem_frames) pos = 0;
        }
        cutoff_now += (cutoff - cutoff_now) * 0.0004f;
        const float k = 1.0f - expf(-6.2832f * cutoff_now / 48000.0f);
        lp[0] += (ml - lp[0]) * k;
        lp[1] += (lp[0] - lp[1]) * k;
        lp[2] += (mr - lp[2]) * k;
        lp[3] += (lp[2] - lp[3]) * k;
        float l = lp[1], r = lp[3];
        for (int v = 0; v < VOICES; v++) {
            Voice *q = &voices[v];
            if (!q->s) continue;
            uint32_t at = (uint32_t)q->pos;
            if (at + 1 >= q->s->frames) { q->s = NULL; continue; }
            const float f = (float)(q->pos - at), *d = q->s->data + at * 2;
            l += (d[0] + (d[2] - d[0]) * f) * q->l;
            r += (d[1] + (d[3] - d[1]) * f) * q->r;
            q->pos += q->rate;
        }
        master_now += (master - master_now) * 0.0006f;
        left[i] = tanhf(l * master_now);
        right[i] = tanhf(r * master_now);
    }
    atomic_store(&music_pos, pos);
}

/// Starts the audio output. Without it the game still runs, silently.
int32_t tt_audio_open(void) {
    @autoreleasepool {
        if (hidden) return 0;
        AVAudioFormat *f = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:48000 channels:2];
        engine = [AVAudioEngine new];
        source = [[AVAudioSourceNode alloc] initWithFormat:f
                                               renderBlock:^OSStatus(BOOL *silent, const AudioTimeStamp *ts, AVAudioFrameCount n, AudioBufferList *out) {
            (void)silent;
            (void)ts;
            mix(out->mBuffers[0].mData, out->mBuffers[1].mData, n);
            return noErr;
        }];
        [engine attachNode:source];
        [engine connect:source to:engine.mainMixerNode format:f];
        // Headphones plugged in or out: the engine stops, and has to be started again.
        [NSNotificationCenter.defaultCenter addObserverForName:AVAudioEngineConfigurationChangeNotification
                                                        object:engine
                                                         queue:NSOperationQueue.mainQueue
                                                    usingBlock:^(NSNotification *note) {
            (void)note;
            [engine connect:source to:engine.mainMixerNode format:f];
            [engine startAndReturnError:nil];
        }];
        NSError *err = nil;
        if (![engine startAndReturnError:&err]) {
            NSLog(@"tetris: audio: %@", err);
            return 1;
        }
        return 0;
    }
}

/// Gives the mixer an effect: interleaved stereo at 48 kHz. Each slot is set once, before it plays.
void tt_sample(uint32_t id, const float *data, size_t n) {
    if (id >= MAX_SAMPLES || samples[id].data || n < 4) return;
    float *copy = malloc(n * sizeof *copy);
    memcpy(copy, data, n * sizeof *copy);
    samples[id] = (Sample){copy, (uint32_t)(n / 2)};
}

void tt_play(uint32_t id, float gain, float pan, float rate) {
    if (id >= MAX_SAMPLES || !samples[id].data) return;
    uint32_t head = atomic_load_explicit(&ring_head, memory_order_relaxed);
    if (head - atomic_load_explicit(&ring_tail, memory_order_acquire) >= RING) return;
    ring[head % RING] = (Command){id, rate, gain * sqrtf(1 - pan), gain * sqrtf(1 + pan)};
    atomic_store_explicit(&ring_head, head + 1, memory_order_release);
}

void tt_stem(uint32_t id, const float *data, size_t n) {
    if (id >= MAX_STEMS || stems[id]) return;
    int16_t *copy = malloc(n * sizeof *copy);
    for (size_t i = 0; i < n; i++) copy[i] = (int16_t)(fminf(fmaxf(data[i], -1), 1) * 32767.0f);
    stems[id] = copy;
    stem_frames = (uint32_t)(n / 2);
}

/// Starts the music from the top, once all stems are there.
void tt_music_start(void) {
    for (int i = 0; i < MAX_STEMS; i++)
        if (!stems[i]) return;
    atomic_store(&music_restart, true);
    atomic_store(&music_on, true);
}

void tt_levels(const float *gains, size_t n, float cutoff, float master) {
    for (size_t i = 0; i < n && i < MAX_STEMS; i++) atomic_store(&want_gain[i], gains[i]);
    atomic_store(&want_cutoff, cutoff);
    atomic_store(&want_master, master);
}

/// The music's position in frames.
uint32_t tt_music_pos(void) { return atomic_load(&music_pos); }

/// Runs the mixer without an output device (hidden mode) and writes its peak and RMS level.
void tt_mix_probe(uint32_t frames, float *out, size_t n) {
    if (!hidden || n < 2) return;
    float l[512], r[512];
    double sum = 0;
    float peak = 0;
    uint32_t done = 0;
    for (; done < frames; done += 512) {
        mix(l, r, 512);
        for (int i = 0; i < 512; i++) {
            peak = fmaxf(peak, fmaxf(fabsf(l[i]), fabsf(r[i])));
            sum += l[i] * l[i] + r[i] * r[i];
        }
    }
    out[0] = peak;
    out[1] = (float)sqrt(sum / (2.0 * MAX(done, 1u)));
}

void tt_close(void) {
    @autoreleasepool {
        [engine stop];
        [window orderOut:nil];
    }
}
