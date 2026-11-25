//
//  OSCAnchorOverlay.m
//  VoidLink
//
//  Two styles (rules and numbers in OSCAnchorLogic.h):
//   Flip:  each layer is a backdrop layer (CABackdropLayer) + gaussian blur +
//          colour matrix that outputs "white or black, alpha = gated luma
//          around the dot", clipped to a disc by a bitmap mask and composited
//          normally. Faint light dot on dark pictures, faint dark dot on
//          bright ones, nothing on black. All in the compositor, per frame.
//   Glass: a tiny UIGlassEffect (clear) disc, iOS 26+ (else flip). It ignores
//          the picture, so every 0.1 s the decoded-frame luma map
//          (StreamLumaProbe) sets each dot's view alpha between "opacity on
//          dark" and "opacity on bright", fading to 0 below luma 0.035.
//          Without a map (legacy pacing, stream paused) it stays at the dark
//          opacity.
//  Both: off on flat pictures (two maps in a row) with a 0.3 s fade.
//  CABackdropLayer, CAFilter and +[NSValue valueWithCAColorMatrix:] are
//  private and looked up by name; when missing the flip style draws nothing
//  and the log says so once. (A matrix boxed with valueWithBytes:objCType: is
//  silently ignored by the filter; it must be the system's own boxing.)
//  The dots sit in a touch-transparent view right above the StreamView, under
//  the OSC art; hidden (and the probe off) whenever they are not shown, so the
//  compositor does no backdrop work then.
//  Idle: after `idle` seconds without activity the dots ease to the rest
//  level; activity brings them back in 0.2 s. Activity = landing on a stick /
//  the d-pad, or landing somewhere other than last time (mashing one button
//  doesn't count); holding a stick / the d-pad counts throughout. The tuner
//  keeps them at full level (rest level while its rest slider is dragged).
//

#import "OSCAnchorOverlay.h"
#import <objc/message.h>
#import "LocalizationHelper.h"
#import "Logger.h"
#import "StreamLumaProbe.h"
#include "OSCAnchorLogic.h"

NSString *const OSCAnchorStyleDefaultsKey = @"OSCAnchorStyle";
static NSString *const k_keys[OSC_ANCHOR_P_N] = {@"OSCAnchorAlpha", @"OSCAnchorAlphaBright", @"OSCAnchorDiameter", @"OSCAnchorIdle", @"OSCAnchorRest"};

#define L(key) [LocalizationHelper localizedStringForKey:key]   // literal keys only (format function)

@interface OSCAnchorTuner : UIControl   // touches outside its controls end here, never reach the stream
- (void)sync;
@end

static __weak UIView *g_view;                 // the OSC view (StreamFrameViewController.view)
static const void *g_owner;                   // identity only: the OnScreenControls driving the dots
static CGPoint g_pt[2]; static unsigned g_have;
static int g_hidden, g_off, g_editing;
static osc_anchor_params g_p; static BOOL g_loaded;
static UIView *g_host;                                              // holds the dots, no touches
static CALayer *g_layer[2][OSC_ANCHOR_MAX_LAYERS]; static int g_n;  // flip: g_n layers per dot (bottom to top)
static UIVisualEffectView *g_glass[2];                              // glass: one disc per dot
static int g_built_style = -1; static double g_built_size = -1; static CGFloat g_built_scale;
static BOOL g_warned, g_shown;
// idle
static double g_level = 1, g_last_active; static int g_last_touch = -1, g_held; static NSTimer *g_idle_timer; static BOOL g_rest_preview;
// probe: dot positions within the frame (0..1), glass alpha per dot (-1 = no probe), picture factor (0 = flat)
static double g_uv[2][2], g_ga[2] = {-1, -1}, g_scene = 1, g_fade_until; static int g_flat_runs; static uint64_t g_probe_seq; static NSTimer *g_probe_timer;
static CGRect (^g_video_rect)(void);
static __weak OSCAnchorTuner *g_tuner;
static BOOL g_tuner_requested;

static BOOL glass_ok(void) {
#if defined(__IPHONE_26_0)
    if (@available(iOS 26.0, *)) return YES;
#endif
    return NO;
}
static void load_params(void) {
    if (g_loaded) return;
    g_loaded = YES; g_p = osc_anchor_defaults();
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    id m = [d objectForKey:OSCAnchorStyleDefaultsKey];
    g_p.style = osc_anchor_style([m respondsToSelector:@selector(intValue)] ? [m intValue] : g_p.style, glass_ok());
    for (int i = 0; i < OSC_ANCHOR_P_N; i++) {
        id v = [d objectForKey:k_keys[i]];
        if ([v respondsToSelector:@selector(doubleValue)]) *osc_anchor_field(&g_p, i) = osc_anchor_value(i, [v doubleValue]);
    }
}
static void save_params(void) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    [d setInteger:g_p.style forKey:OSCAnchorStyleDefaultsKey];
    for (int i = 0; i < OSC_ANCHOR_P_N; i++) [d setDouble:*osc_anchor_field(&g_p, i) forKey:k_keys[i]];
}

static id ca_filter(NSString *type) {   // private CAFilter by name; nil when unavailable
    Class fc = NSClassFromString(@"CAFilter"); SEL make = NSSelectorFromString(@"filterWithType:");
    if (!fc || ![fc respondsToSelector:make]) return nil;
    return ((id (*)(id, SEL, id))objc_msgSend)(fc, make, type);
}
static id blur_filter(double r) {
    id f = ca_filter(@"gaussianBlur");
    @try { [f setValue:@(r) forKey:@"inputRadius"]; [f setValue:@YES forKey:@"inputNormalizeEdges"]; }   // don't sample outside the frame as transparent
    @catch (NSException *e) { return nil; }
    return f;
}
// Same layout as the private CAColorMatrix (4 x 5, rows = output RGBA).
typedef struct { float m11, m12, m13, m14, m15, m21, m22, m23, m24, m25, m31, m32, m33, m34, m35, m41, m42, m43, m44, m45; } VLColorMatrix;
static id gate_filter(const osc_anchor_layer *l) {
    id f = ca_filter(@"colorMatrix");
    VLColorMatrix m; _Static_assert(sizeof m == 20 * sizeof(float), "colour matrix is 20 floats");
    osc_anchor_gate_matrix(l, (float *)&m);
    SEL box = NSSelectorFromString(@"valueWithCAColorMatrix:");
    if (!f || ![NSValue respondsToSelector:box]) return nil;
    NSValue *v = ((NSValue *(*)(id, SEL, VLColorMatrix))objc_msgSend)(NSValue.class, box, m);
    @try { [f setValue:v forKey:@"inputColorMatrix"]; }
    @catch (NSException *e) { return nil; }
    return f;
}
static CGImageRef mask_image(const osc_anchor_layer *l, CGFloat scale) CF_RETURNS_RETAINED {
    int n = (int)lround(osc_anchor_layer_side(l) * scale);
    CGContextRef cx = CGBitmapContextCreate(NULL, (size_t)n, (size_t)n, 8, (size_t)n, NULL, (CGBitmapInfo)kCGImageAlphaOnly);
    if (!cx) return NULL;
    if (CGBitmapContextGetBytesPerRow(cx) == (size_t)n) osc_anchor_mask(l, scale, n, CGBitmapContextGetData(cx));
    CGImageRef img = CGBitmapContextCreateImage(cx); CGContextRelease(cx);
    return img;
}
// One flip layer: backdrop + [blur, gate] + bitmap mask. nil when the private pieces are missing.
static CALayer *make_layer(const osc_anchor_layer *l, CGFloat scale) {
    Class bc = NSClassFromString(@"CABackdropLayer");
    id blur = blur_filter(l->blur), gate = gate_filter(l);
    CGImageRef img = bc && blur && gate ? mask_image(l, scale) : NULL;
    if (!img) return nil;
    int side = osc_anchor_layer_side(l);
    CALayer *b = [bc layer]; b.bounds = CGRectMake(0, 0, side, side); b.filters = @[blur, gate];
    CALayer *m = [CALayer layer]; m.frame = b.bounds; m.contentsScale = scale; m.contents = (__bridge id)img; b.mask = m;
    CGImageRelease(img);
    return b;
}
// Clear glass disc, dark appearance (the light one is far too bright on dark pictures).
static UIVisualEffectView *make_glass(double d) {
#if defined(__IPHONE_26_0)
    if (@available(iOS 26.0, *)) {
        UIVisualEffectView *v = [[UIVisualEffectView alloc] initWithEffect:[UIGlassEffect effectWithStyle:UIGlassEffectStyleClear]];
        v.bounds = CGRectMake(0, 0, d, d); v.cornerConfiguration = [UICornerConfiguration capsuleConfiguration];
        v.overrideUserInterfaceStyle = UIUserInterfaceStyleDark; v.userInteractionEnabled = NO;
        return v;
    }
#endif
    (void)d; return nil;
}
static void teardown(void) {
    for (int i = 0; i < 2; i++) {
        for (int j = 0; j < OSC_ANCHOR_MAX_LAYERS; j++) { [g_layer[i][j] removeFromSuperlayer]; g_layer[i][j] = nil; }
        [g_glass[i] removeFromSuperview]; g_glass[i] = nil;
    }
    g_n = 0;
}
static void build(CGFloat scale) {
    teardown();
    BOOL ok = YES;
    if (g_p.style == OSC_ANCHOR_GLASS) {
        for (int i = 0; i < 2; i++) { g_glass[i] = make_glass(g_p.size); if (g_glass[i]) [g_host addSubview:g_glass[i]]; else ok = NO; }
        if (!ok && !g_warned) Log(LOG_W, @"[OSC anchor] no glass material (UIGlassEffect, iOS 26+); glass dots not drawn");
    } else {
        osc_anchor_layer Ls[OSC_ANCHOR_MAX_LAYERS]; g_n = osc_anchor_layers(g_p.style, g_p.size, Ls);
        for (int j = 0; j < g_n; j++) for (int i = 0; i < 2; i++) {
            g_layer[i][j] = make_layer(&Ls[j], scale);
            if (g_layer[i][j]) [g_host.layer addSublayer:g_layer[i][j]]; else ok = NO;
        }
        if (!ok && !g_warned) Log(LOG_W, @"[OSC anchor] CABackdropLayer / CAFilter gaussianBlur, colorMatrix / valueWithCAColorMatrix: unavailable; flip dots not drawn");
    }
    if (!ok) { g_warned = YES; teardown(); }
    g_built_style = g_p.style; g_built_size = g_p.size; g_built_scale = scale;
}
// Flip layers = opacity x level x picture; glass discs = their own luma-based
// alpha (dark opacity without a probe) x level x picture. dur > 0 animates.
static void put_level(double dur) {
    double k = g_level * g_scene;
    g_fade_until = CACurrentMediaTime() + fmax(0, dur);
    [CATransaction begin];
    if (dur > 0) [CATransaction setAnimationDuration:dur]; else [CATransaction setDisableActions:YES];
    for (int i = 0; i < 2; i++) for (int j = 0; j < g_n; j++) g_layer[i][j].opacity = (float)(g_p.alpha * k);
    [CATransaction commit];
    CGFloat a0 = (CGFloat)((g_ga[0] >= 0 ? g_ga[0] : g_p.alpha) * k), a1 = (CGFloat)((g_ga[1] >= 0 ? g_ga[1] : g_p.alpha) * k);
    if (dur > 0 && g_glass[0]) [UIView animateWithDuration:dur delay:0 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                                                animations:^{ g_glass[0].alpha = a0; g_glass[1].alpha = a1; } completion:nil];
    else { g_glass[0].alpha = a0; g_glass[1].alpha = a1; }
}
static double want_level(void) {
    if (g_tuner) return g_rest_preview ? g_p.rest : 1;
    return osc_anchor_level(CACurrentMediaTime() - g_last_active, g_held, g_p.idle, g_p.rest);
}
static void idle_fire(void);
static void idle_arm(void) {
    [g_idle_timer invalidate]; g_idle_timer = nil;
    if (!g_shown || g_tuner || !(g_p.idle > 0) || g_held || g_level < 1) return;
    double wait = fmax(0.05, g_last_active + g_p.idle - CACurrentMediaTime());
    g_idle_timer = [NSTimer timerWithTimeInterval:wait repeats:NO block:^(NSTimer *t) { (void)t; g_idle_timer = nil; idle_fire(); }];
    [NSRunLoop.mainRunLoop addTimer:g_idle_timer forMode:NSRunLoopCommonModes];
}
static void idle_fire(void) {
    double lv = want_level();
    if (lv < 1 && g_shown) { g_level = lv; put_level(1.2); } else idle_arm();
}
static void active(void) {
    g_last_active = CACurrentMediaTime();
    if (g_level < 1 && g_shown) { g_level = 1; put_level(0.2); }
    idle_arm();
}
// Every 0.1 s: read the luma map, decide the picture factor and the glass
// alphas, write only on change. A map older than 1 s = no probe.
// Dot positions within the decoded frame (0..1). Re-read on every tick: the
// keyboard lift and snap-to-top move the video without an OSC layout pass.
static void update_uv(UIView *view) {
    CGRect video = g_video_rect ? g_video_rect() : CGRectNull;
    if (CGRectIsNull(video) || CGRectIsEmpty(video)) video = view.bounds;
    for (int i = 0; i < 2; i++) {
        g_uv[i][0] = (g_pt[i].x - video.origin.x) / video.size.width;
        g_uv[i][1] = (g_pt[i].y - video.origin.y) / video.size.height;
    }
}
static void probe_tick(void) {
    UIView *view = g_view;
    if (!g_shown || !view.window) { [g_probe_timer invalidate]; g_probe_timer = nil; StreamLumaProbe.shared.enabled = NO; return; }
    // Backgrounded (PiP keeps decoding): nothing to see, don't sample.
    BOOL fg = UIApplication.sharedApplication.applicationState != UIApplicationStateBackground;
    StreamLumaProbe.shared.enabled = fg;
    if (!fg) return;
    update_uv(view);
    static uint8_t px[StreamLumaProbeWidth * StreamLumaProbeMaxHeight]; int w = 0, h = 0; CFTimeInterval age = 0;
    uint64_t seq = [StreamLumaProbe.shared readInto:px capacity:(int)sizeof px width:&w height:&h age:&age];
    double ga[2] = {g_ga[0], g_ga[1]};
    if (!seq || age > 1.0) { ga[0] = ga[1] = -1; g_flat_runs = 0; }
    else if (seq != g_probe_seq) {
        double mean, sd; osc_anchor_probe_centre(px, w, h, &mean, &sd);
        int flat = g_have != 0;
        for (int i = 0; i < 2; i++) {
            double Lum = osc_anchor_probe_local(px, w, h, g_uv[i][0], g_uv[i][1]);
            if (Lum < 0) Lum = 0;   // outside the frame: letterbox
            if (g_have >> i & 1) flat &= osc_anchor_scene_flat(mean, sd, Lum);   // an absent dot has no say
            double want = osc_anchor_glass_alpha(Lum, g_p.alpha, g_p.alpha_hi);
            ga[i] = ga[i] < 0 ? want : ga[i] + (want - ga[i]) * 0.5;   // half-way per map: no jitter on moving pictures
        }
        g_flat_runs = flat ? g_flat_runs + 1 : 0;
    }
    g_probe_seq = seq;
    double scene = osc_anchor_scene(g_flat_runs);
    BOOL glass = g_glass[0] != nil, moved = scene != g_scene;
    if (glass) for (int i = 0; i < 2; i++) moved |= fabs(ga[i] - g_ga[i]) > 0.004;
    g_ga[0] = ga[0]; g_ga[1] = ga[1];
    if (!moved) return;
    double dur = scene != g_scene ? 0.3 : 0.15;
    g_scene = scene;
    put_level(fmax(dur, g_fade_until - CACurrentMediaTime()));   // don't rush an idle fade in progress
}
static void apply(void) {
    UIView *view = g_view;
    if (!view) return;
    load_params();
    if (!g_host) { g_host = [UIView new]; g_host.userInteractionEnabled = NO; g_host.accessibilityIdentifier = @"osc.anchor"; }
    {
        // Right above the video and under the OSC art and widgets. The video is
        // the StreamView (AVSB) or the Metal view the stream VC keeps above it
        // (StreamView.metalVideoSiblingView); both get re-stacked on every
        // settings close, so the slot is checked on each pass.
        NSArray<UIView *> *subs = view.subviews;
        NSInteger top = -1;
        for (NSInteger i = 0; i < (NSInteger)subs.count; i++) {
            UIView *v = subs[i];
            if (![v isKindOfClass:NSClassFromString(@"StreamView")]) continue;
            top = MAX(top, i);
            UIView *metal = [v respondsToSelector:NSSelectorFromString(@"metalVideoSiblingView")] ? [v valueForKey:@"metalVideoSiblingView"] : nil;
            NSUInteger mi = metal ? [subs indexOfObjectIdenticalTo:metal] : NSNotFound;
            if (mi != NSNotFound) top = MAX(top, (NSInteger)mi);
        }
        NSUInteger at = g_host.superview == view ? [subs indexOfObjectIdenticalTo:g_host] : NSNotFound;
        if (top < 0) { if (at == NSNotFound) [view addSubview:g_host]; }
        else if (at == NSNotFound || (NSInteger)at < top) [view insertSubview:g_host aboveSubview:subs[top]];
    }
    g_host.frame = view.bounds;
    BOOL show = osc_anchor_visible(g_p.style, g_hidden, g_off || g_editing, g_tuner != nil) && g_have;
    g_host.hidden = !show;
    g_tuner.hidden = g_editing;
    if (show && !g_shown) { g_last_active = CACurrentMediaTime(); g_ga[0] = g_ga[1] = -1; g_scene = 1; g_flat_runs = 0; }
    g_shown = show;
    StreamLumaProbe.shared.enabled = show;
    if (show && !g_probe_timer) {
        g_probe_timer = [NSTimer timerWithTimeInterval:0.1 repeats:YES block:^(NSTimer *t) { (void)t; probe_tick(); }];
        [NSRunLoop.mainRunLoop addTimer:g_probe_timer forMode:NSRunLoopCommonModes];
    } else if (!show && g_probe_timer) { [g_probe_timer invalidate]; g_probe_timer = nil; }
    if (show) {
        CGFloat scale = fmax(1, view.traitCollection.displayScale);
        if (g_built_style != g_p.style || g_built_size != g_p.size || g_built_scale != scale) build(scale);
        update_uv(view);
        [CATransaction begin]; [CATransaction setDisableActions:YES];
        for (int i = 0; i < 2; i++) {
            BOOL on = (g_have >> i & 1) != 0;
            CGPoint c = CGPointMake(round(g_pt[i].x * scale) / scale, round(g_pt[i].y * scale) / scale);   // pixel-aligned: even-point layers keep the mask unresampled
            for (int j = 0; j < g_n; j++) { g_layer[i][j].hidden = !on; g_layer[i][j].position = c; }
            g_glass[i].hidden = !on; g_glass[i].center = c;
        }
        [CATransaction commit];
        g_level = want_level(); put_level(0);
    }
    idle_arm();
}

// ---- Tuner ----
static BOOL is_percent(int i) { return i == OSC_ANCHOR_P_ALPHA || i == OSC_ANCHOR_P_ALPHA_HI || i == OSC_ANCHOR_P_REST; }
static NSString *value_text(int i, double v) {
    return is_percent(i) ? [NSString stringWithFormat:@"%.0f%%", v * 100] : i == OSC_ANCHOR_P_IDLE ? [NSString stringWithFormat:@"%.0f s", v] : [NSString stringWithFormat:@"%.1f", v];
}
@implementation OSCAnchorTuner {
    UISegmentedControl *_style; UISlider *_slider[OSC_ANCHOR_P_N]; UILabel *_name[OSC_ANCHOR_P_N], *_value[OSC_ANCHOR_P_N]; UIView *_row[OSC_ANCHOR_P_N];
}
- (instancetype)init {
    if (!(self = [super initWithFrame:CGRectZero])) return nil;
    self.translatesAutoresizingMaskIntoConstraints = NO; self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.layer.cornerRadius = 14; self.layer.cornerCurve = kCACornerCurveContinuous; self.clipsToBounds = YES;
    self.accessibilityIdentifier = @"osc.anchor.tuner";
    UIVisualEffectView *mat = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterialDark]];
    mat.translatesAutoresizingMaskIntoConstraints = NO; [self addSubview:mat];
    UIFont *font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    _style = [[UISegmentedControl alloc] initWithItems:@[[OSCAnchorOverlay localizedTitleForStyle:OSC_ANCHOR_OFF], [OSCAnchorOverlay localizedTitleForStyle:OSC_ANCHOR_FLIP], [OSCAnchorOverlay localizedTitleForStyle:OSC_ANCHOR_GLASS]]];
    _style.apportionsSegmentWidthsByContent = YES;
    [_style setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [_style setTitleTextAttributes:@{NSFontAttributeName: font} forState:UIControlStateNormal];
    if (!glass_ok()) [_style setEnabled:NO forSegmentAtIndex:2];
    [_style addTarget:self action:@selector(styleChanged) forControlEvents:UIControlEventValueChanged];
    UIStackView *top = [[UIStackView alloc] initWithArrangedSubviews:@[_style]]; top.spacing = 8; top.alignment = UIStackViewAlignmentCenter;
    UIView *gap = [UIView new]; [gap setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal]; [top addArrangedSubview:gap];
    UIButton *reset = [UIButton buttonWithType:UIButtonTypeSystem], *done = [UIButton buttonWithType:UIButtonTypeSystem];
    [reset setTitle:L(@"Restore Defaults") forState:UIControlStateNormal]; [done setTitle:L(@"Done") forState:UIControlStateNormal];
    reset.titleLabel.font = font; done.titleLabel.font = [UIFont systemFontOfSize:font.pointSize weight:UIFontWeightSemibold];
    [reset addTarget:self action:@selector(reset) forControlEvents:UIControlEventTouchUpInside];
    [done addTarget:self action:@selector(done) forControlEvents:UIControlEventTouchUpInside];
    for (UIView *v in @[reset, done]) { [v setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal]; [top addArrangedSubview:v]; }
    [top setCustomSpacing:14 afterView:reset];
    UIStackView *rows = [[UIStackView alloc] initWithArrangedSubviews:@[top]]; rows.axis = UILayoutConstraintAxisVertical; rows.spacing = 4;
    rows.translatesAutoresizingMaskIntoConstraints = NO; [mat.contentView addSubview:rows];
    NSString *names[OSC_ANCHOR_P_N] = {0};
    names[OSC_ANCHOR_P_ALPHA] = L(@"Opacity"); names[OSC_ANCHOR_P_ALPHA_HI] = L(@"Opacity on bright"); names[OSC_ANCHOR_P_SIZE] = L(@"Dot size");
    names[OSC_ANCHOR_P_IDLE] = L(@"Idle seconds"); names[OSC_ANCHOR_P_REST] = L(@"Rest level");
    for (int i = 0; i < OSC_ANCHOR_P_N; i++) {
        UILabel *name = _name[i] = [UILabel new]; name.text = names[i]; name.font = font; name.textColor = UIColor.labelColor;
        name.adjustsFontSizeToFitWidth = YES; name.minimumScaleFactor = 0.7;
        UISlider *s = _slider[i] = [UISlider new]; s.minimumValue = (float)k_osc_anchor_range[i].lo; s.maximumValue = (float)k_osc_anchor_range[i].hi; s.tag = i;
        s.accessibilityLabel = names[i];
        [s addTarget:self action:@selector(sliderChanged:) forControlEvents:UIControlEventValueChanged];
        if (i == OSC_ANCHOR_P_REST) {   // drawn at the rest level while dragged
            [s addTarget:self action:@selector(restDown) forControlEvents:UIControlEventTouchDown];
            [s addTarget:self action:@selector(restUp) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
        }
        UILabel *v = _value[i] = [UILabel new]; v.font = [UIFont monospacedDigitSystemFontOfSize:font.pointSize weight:UIFontWeightRegular];
        v.textColor = UIColor.secondaryLabelColor; v.textAlignment = NSTextAlignmentRight;
        UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[name, s, v]]; row.spacing = 10; row.alignment = UIStackViewAlignmentCenter;
        _row[i] = row; [rows addArrangedSubview:row];
        [NSLayoutConstraint activateConstraints:@[[name.widthAnchor constraintEqualToConstant:110], [v.widthAnchor constraintEqualToConstant:44]]];
    }
    [NSLayoutConstraint activateConstraints:@[
        [mat.topAnchor constraintEqualToAnchor:self.topAnchor], [mat.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
        [mat.leadingAnchor constraintEqualToAnchor:self.leadingAnchor], [mat.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [rows.topAnchor constraintEqualToAnchor:mat.contentView.topAnchor constant:10], [rows.bottomAnchor constraintEqualToAnchor:mat.contentView.bottomAnchor constant:-8],
        [rows.leadingAnchor constraintEqualToAnchor:mat.contentView.leadingAnchor constant:14], [rows.trailingAnchor constraintEqualToAnchor:mat.contentView.trailingAnchor constant:-14],
    ]];
    [self sync];
    return self;
}
// Touches on the bar outside its controls travel up the responder chain to
// here; not calling super keeps them from reaching the stream as input.
- (void)touchesBegan:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e { (void)t; (void)e; }
- (void)touchesMoved:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e { (void)t; (void)e; }
- (void)touchesEnded:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e { (void)t; (void)e; }
- (void)touchesCancelled:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e { (void)t; (void)e; }
- (void)sync {
    for (int i = 0; i < 3; i++) if (k_osc_anchor_styles[i] == g_p.style) _style.selectedSegmentIndex = i;
    // Glass has two opacity ends; the first slider is the dark one.
    _name[OSC_ANCHOR_P_ALPHA].text = _slider[OSC_ANCHOR_P_ALPHA].accessibilityLabel = g_p.style == OSC_ANCHOR_GLASS ? L(@"Opacity on dark") : L(@"Opacity");
    for (int i = 0; i < OSC_ANCHOR_P_N; i++) {
        double v = *osc_anchor_field(&g_p, i);
        _slider[i].value = (float)v; _value[i].text = value_text(i, v);
        _row[i].hidden = !osc_anchor_param_shown(i, g_p.style);
    }
}
- (void)styleChanged {
    NSInteger i = _style.selectedSegmentIndex;
    g_p.style = osc_anchor_style(i >= 0 && i < 3 ? k_osc_anchor_styles[i] : OSC_ANCHOR_GLASS, glass_ok()); save_params(); [self sync]; apply();
}
- (void)sliderChanged:(UISlider *)s {
    int i = (int)s.tag; double v = osc_anchor_value(i, i == OSC_ANCHOR_P_IDLE ? round(s.value) : s.value);
    *osc_anchor_field(&g_p, i) = v; _value[i].text = value_text(i, v);
    save_params(); apply();
}
- (void)restDown { g_rest_preview = YES; apply(); }
- (void)restUp { g_rest_preview = NO; apply(); }
- (void)reset { g_p = osc_anchor_defaults(); g_p.style = osc_anchor_style(g_p.style, glass_ok()); save_params(); [self sync]; apply(); }
- (void)done {
    Log(LOG_I, @"[OSC anchor] tuner closed: style %d, opacity %.0f%%, bright %.0f%%, size %.1f pt, idle %.0f s -> %.0f%%, probe %@",
        g_p.style, g_p.alpha * 100, g_p.alpha_hi * 100, g_p.size, g_p.idle, g_p.rest * 100, g_ga[0] >= 0 || g_ga[1] >= 0 ? @"yes" : @"no");
    [self removeFromSuperview]; g_tuner = nil; g_rest_preview = NO; g_last_active = CACurrentMediaTime(); apply();
}
@end

@implementation OSCAnchorOverlay

+ (void)updateOwner:(id)owner view:(UIView *)view dpad:(CGPoint)dpad abxy:(CGPoint)abxy have:(unsigned)have hidden:(BOOL)hidden off:(BOOL)off {
    if (!view) return;
    if (g_view && g_view != view) [g_tuner removeFromSuperview];   // a new stream view: the old bar goes with the old view
    if ((int)hidden != g_hidden) g_last_active = CACurrentMediaTime();   // showing / hiding the OSC is activity too
    g_owner = (__bridge const void *)owner; g_view = view;
    g_pt[0] = dpad; g_pt[1] = abxy; g_have = have & 3;
    g_hidden = hidden; g_off = off;
    apply();
}

+ (void)ownerGone:(id)owner {
    if (g_owner != (__bridge const void *)owner) return;   // a newer OnScreenControls already took over
    g_owner = NULL; g_have = 0;
    apply();
}

+ (void)setEditing:(BOOL)editing {
    if ((int)editing == g_editing) return;
    g_editing = editing;
    apply();
}

+ (void)noteTouchKind:(int)kind key:(int)key {
    if (osc_anchor_touch_active(&g_last_touch, kind, key)) active();
}

+ (void)noteHeld:(BOOL)held {
    int h = held ? 1 : 0;
    if (h == g_held) return;
    g_held = h;
    active();
}

+ (void)setVideoRectProvider:(CGRect (^)(void))provider {
    g_video_rect = [provider copy];
}

+ (void)refresh { apply(); }

+ (BOOL)glassAvailable { return glass_ok(); }

+ (NSInteger)effectiveStyle { load_params(); return g_p.style; }

+ (void)setStyle:(NSInteger)style {
    load_params();
    g_p.style = osc_anchor_style((int)style, glass_ok());
    save_params();
    [g_tuner sync];
    apply();
}

+ (NSString *)localizedTitleForStyle:(NSInteger)style {
    switch (style) {
        case OSC_ANCHOR_FLIP: return L(@"Anchor Style: Flip");
        case OSC_ANCHOR_GLASS: return L(@"Anchor Style: Glass");
        default: return L(@"Anchor Style: Off");
    }
}

+ (void)requestTuner { g_tuner_requested = YES; }

+ (void)openTunerIfRequested {
    if (!g_tuner_requested) return;
    g_tuner_requested = NO;
    UIView *view = g_view;
    if (!view || !view.window) { Log(LOG_W, @"[OSC anchor] no stream view; tuner not opened"); return; }
    if (g_tuner) { [view bringSubviewToFront:g_tuner]; return; }
    load_params();
    OSCAnchorTuner *t = [OSCAnchorTuner new];
    [view addSubview:t]; g_tuner = t;
    NSLayoutConstraint *w = [t.widthAnchor constraintEqualToConstant:520]; w.priority = UILayoutPriorityDefaultHigh;
    [NSLayoutConstraint activateConstraints:@[
        [t.topAnchor constraintEqualToAnchor:view.safeAreaLayoutGuide.topAnchor constant:10], [t.centerXAnchor constraintEqualToAnchor:view.centerXAnchor],
        w, [t.widthAnchor constraintLessThanOrEqualToAnchor:view.widthAnchor constant:-32],
    ]];
    apply();
    Log(LOG_I, @"[OSC anchor] tuner opened");
}

@end
