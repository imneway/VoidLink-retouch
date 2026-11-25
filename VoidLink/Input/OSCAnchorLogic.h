//
//  OSCAnchorLogic.h
//  VoidLink
//
//  Pure logic for the reference dots shown while the OSC is hidden
//  (translucent): where nothing on screen tells the thumbs where the d-pad and
//  ABXY are, one still dot marks the d-pad centre and one the ABXY centre.
//  Ported from S2Arm (ios/dmpad_anchor_logic.h, 2026-11-25). Header-only,
//  every function static inline; OSCAnchorOverlay.m is the only user.
//
//  Two styles:
//   Flip:  drawn in the compositor. Each layer is a white or black disc whose
//          alpha = overall opacity x gate(surrounding luma) x mask(shape),
//          gate = clamp((luma - lo) / (hi - lo)), luma = average of a small
//          blurred patch around the dot. White over b: b + a(1 - b); black:
//          b(1 - a). The white layer's gate starts at 0.035, so a black frame
//          shows no dot. A black layer on top (gate 0.45..0.55) flips the dot
//          to a faint dark one on bright pictures.
//   Glass: a tiny system glass disc (UIGlassEffect clear, iOS 26+). It ignores
//          the picture and shows even on black, so the decoded-frame luma
//          probe (StreamLumaProbe, ~10 Hz) tells how bright the picture is
//          around each dot; its alpha runs from "opacity on dark" to
//          "opacity on bright" and fades to 0 below luma 0.035.
//

#pragma once
#include <math.h>

// Stored in NSUserDefaults: 2 flip, 5 glass (the numbers match S2Arm).
enum { OSC_ANCHOR_OFF = 0, OSC_ANCHOR_FLIP = 2, OSC_ANCHOR_GLASS = 5 };
static const int k_osc_anchor_styles[3] = {OSC_ANCHOR_OFF, OSC_ANCHOR_FLIP, OSC_ANCHOR_GLASS};   // tuner segment order
// Stored value -> effective style. Default glass; without the glass material
// (before iOS 26) glass falls back to flip.
static inline int osc_anchor_style(int s, int glass_ok) {
    if (s == OSC_ANCHOR_OFF || s == OSC_ANCHOR_FLIP) return s;
    return glass_ok ? OSC_ANCHOR_GLASS : OSC_ANCHOR_FLIP;
}

// alpha: overall opacity 0..1. Flip: 0.5 = the strength tuned on the still
//   test bench, and is every layer's opacity; glass: the view alpha on dark
//   pictures. alpha_hi: glass view alpha on bright pictures.
// size: dot diameter in points (not scaled with the layout: it is for the eye,
//   not a hit target). idle: seconds without "activity" before dropping to the
//   rest level (0 = never). rest: rest level as a fraction (0 = fade out).
typedef struct { int style; double alpha, alpha_hi, size, idle, rest; } osc_anchor_params;
enum { OSC_ANCHOR_P_ALPHA, OSC_ANCHOR_P_ALPHA_HI, OSC_ANCHOR_P_SIZE, OSC_ANCHOR_P_IDLE, OSC_ANCHOR_P_REST, OSC_ANCHOR_P_N };
typedef struct { double lo, hi, def; } osc_anchor_range;
static const osc_anchor_range k_osc_anchor_range[OSC_ANCHOR_P_N] = {
    {0, 1, 0.5},       // alpha
    {0, 1, 0.8},       // alpha_hi
    {4, 24, 8},        // size
    {0, 30, 5},        // idle
    {0, 1, 0.35},      // rest
};
static inline double *osc_anchor_field(osc_anchor_params *p, int i) {
    switch (i) {
    case OSC_ANCHOR_P_ALPHA: return &p->alpha;
    case OSC_ANCHOR_P_ALPHA_HI: return &p->alpha_hi;
    case OSC_ANCHOR_P_SIZE: return &p->size;
    case OSC_ANCHOR_P_IDLE: return &p->idle;
    case OSC_ANCHOR_P_REST: return &p->rest;
    default: return NULL;
    }
}
// Stored value -> effective value: non-finite -> default, clamped to range.
static inline double osc_anchor_value(int i, double v) {
    if (i < 0 || i >= OSC_ANCHOR_P_N) return 0;
    const osc_anchor_range *r = &k_osc_anchor_range[i];
    return isfinite(v) ? fmin(r->hi, fmax(r->lo, v)) : r->def;
}
// Is this parameter's slider shown: none while off; "opacity on bright" only for glass.
static inline int osc_anchor_param_shown(int i, int style) {
    return style != OSC_ANCHOR_OFF && i >= 0 && i < OSC_ANCHOR_P_N && (i != OSC_ANCHOR_P_ALPHA_HI || style == OSC_ANCHOR_GLASS);
}
static inline osc_anchor_params osc_anchor_defaults(void) {
    osc_anchor_params p = {OSC_ANCHOR_GLASS, 0, 0, 0, 0, 0};
    for (int i = 0; i < OSC_ANCHOR_P_N; i++) *osc_anchor_field(&p, i) = k_osc_anchor_range[i].def;
    return p;
}

// ---- Flip style layers ----
// One layer = a white or black disc, alpha = overall opacity x gate x mask.
// mask = 2w x shape, capped at 1: w is the layer's opacity at overall 0.5 (the
// tuned number); the factor 2 lets the layer's opacity equal the overall opacity.
// white: 1 white / 0 black; lo, hi: gate ends; blur: radius (pt) of the blur
// used to read the surrounding luma; r: radius (pt); soft: edge half-width.
typedef struct { int white; double lo, hi, blur, w, r, soft; } osc_anchor_layer;
#define OSC_ANCHOR_MAX_LAYERS 2
// Layers of the flip style, bottom to top; 0 for other styles. d = dot
// diameter; radii scale with d / 8 (tuned at d = 8).
static inline int osc_anchor_layers(int style, double d, osc_anchor_layer out[OSC_ANCHOR_MAX_LAYERS]) {
    if (style != OSC_ANCHOR_FLIP) return 0;
    out[0] = (osc_anchor_layer){1, 0.035, 0.11, 6, 0.12, 3.5 * d / 8, 0.3};
    out[1] = (osc_anchor_layer){0, 0.45, 0.55, 6, 0.17, 3.5 * d / 8, 0.3};
    return 2;
}
// Mask value 0..1 at (dx, dy) pt from the dot centre: linear edge of width 2·soft.
static inline double osc_anchor_cover(const osc_anchor_layer *l, double dx, double dy) {
    double e = fmax(l->soft, 1e-3);
    return fmin(1, 2 * l->w * fmin(1, fmax(0, (l->r - hypot(dx, dy)) / (2 * e) + 0.5)));
}
// Layer side in points (even): fits the shape plus twice the blur radius around it.
static inline int osc_anchor_layer_side(const osc_anchor_layer *l) { return 2 * (int)ceil(l->r + l->soft + 2 * l->blur + 1); }
// Mask bitmap: n x n bytes (n = side x scale), rows top to bottom, sampled at pixel centres.
static inline void osc_anchor_mask(const osc_anchor_layer *l, double scale, int n, unsigned char *out) {
    for (int y = 0; y < n; y++) for (int x = 0; x < n; x++)
        out[y * n + x] = (unsigned char)lround(255 * osc_anchor_cover(l, (x + 0.5 - n / 2.0) / scale, (y + 0.5 - n / 2.0) / scale));
}
// Gate, and the backdrop's colour matrix (4 rows out RGBA x 5 columns in RGBA + constant):
// RGB = white / black (constant), A = (luma - lo) / (hi - lo); the compositor clamps to 0..1.
static inline double osc_anchor_gate(double lum, double lo, double hi) { return fmin(1, fmax(0, (lum - lo) / fmax(hi - lo, 1e-6))); }
static inline void osc_anchor_gate_matrix(const osc_anchor_layer *l, float m[20]) {
    float s = (float)(1 / fmax(l->hi - l->lo, 1e-6));
    for (int i = 0; i < 20; i++) m[i] = 0;
    m[4] = m[9] = m[14] = l->white ? 1 : 0;
    m[15] = 0.2126f * s; m[16] = 0.7152f * s; m[17] = 0.0722f * s; m[19] = -(float)l->lo * s;
}

// ---- Luma probe: glass opacity, no dots on flat pictures ----
// Probe image = the decoded video frame shrunk to w x h luma bytes, rows top to bottom.
// Mean luma 0..1 of the 3 x 3 pixels around (u, v) (0..1 within the frame);
// -1 when outside the frame or no image.
static inline double osc_anchor_probe_local(const unsigned char *px, int w, int h, double u, double v) {
    if (!px || w < 3 || h < 3 || !(u >= 0 && u <= 1 && v >= 0 && v <= 1)) return -1;
    int cx = (int)(u * w), cy = (int)(v * h), sum = 0;
    cx = cx < 1 ? 1 : cx > w - 2 ? w - 2 : cx; cy = cy < 1 ? 1 : cy > h - 2 ? h - 2 : cy;
    for (int y = cy - 1; y <= cy + 1; y++) for (int x = cx - 1; x <= cx + 1; x++) sum += px[y * w + x];
    return sum / (9 * 255.0);
}
// Mean and standard deviation (0..1) of the middle of the frame (x 20%..80%, y 30%..70%).
static inline void osc_anchor_probe_centre(const unsigned char *px, int w, int h, double *mean, double *sd) {
    double s = 0, s2 = 0; int n = 0;
    if (px) for (int y = h * 3 / 10; y < h * 7 / 10; y++) for (int x = w / 5; x < w * 4 / 5; x++) { double v = px[y * w + x] / 255.0; s += v; s2 += v * v; n++; }
    *mean = n ? s / n : 0; *sd = n ? sqrt(fmax(0, s2 / n - (s / n) * (s / n))) : 0;
}
// Flat picture (black / white / grey fades, loading screens): the middle is
// almost uniform and the dot's surroundings match it. No dots on these.
#define OSC_ANCHOR_FLAT_SD 0.02
#define OSC_ANCHOR_FLAT_DIFF 0.04
static inline int osc_anchor_scene_flat(double centre_mean, double centre_sd, double local) {
    return centre_sd < OSC_ANCHOR_FLAT_SD && local >= 0 && fabs(local - centre_mean) < OSC_ANCHOR_FLAT_DIFF;
}
// Picture factor (0 = don't draw, 1 = normal): flat for at least two probe
// images in a row (one alone doesn't count, a single passing frame must not blink the dots).
static inline double osc_anchor_scene(int flat_runs) { return flat_runs >= 2 ? 0 : 1; }
// Glass view alpha for a dot: surrounding luma L from 0.12 to 0.70 moves alpha
// from the dark to the bright opacity; below 0.11 it fades, 0 below 0.035.
// L < 0 (no probe) -> the dark opacity.
static inline double osc_anchor_glass_alpha(double L, double lo_a, double hi_a) {
    if (L < 0) return lo_a;
    return (lo_a + (hi_a - lo_a) * osc_anchor_gate(L, 0.12, 0.70)) * osc_anchor_gate(L, 0.035, 0.11);
}

// ---- Visibility ----
// hidden: OSC hidden (translucent); off: no OSC to mark (suspended, level off,
// editor open); tuning: the tuner is open (drawn even when not hidden, to tune against).
static inline int osc_anchor_visible(int style, int hidden, int off, int tuning) {
    return style != OSC_ANCHOR_OFF && !off && (hidden || tuning);
}

// ---- Idle: drop to the rest level ----
// Nothing senses a thumb approaching, so idle dots never vanish, they only dim.
// Does a finger landing count as activity. kind: OSC_ANCHOR_TOUCH_*; key: which button.
// Stick and d-pad: always. Others: only when landing somewhere other than last
// time (mashing A through dialogue keeps the thumb on A; no dot needed).
// Dead-zone touches do nothing and are not recorded.
enum { OSC_ANCHOR_TOUCH_STREAM = 0, OSC_ANCHOR_TOUCH_BUTTON = 1, OSC_ANCHOR_TOUCH_DPAD = 3, OSC_ANCHOR_TOUCH_STICK = 4, OSC_ANCHOR_TOUCH_DEADZONE = 5 };
static inline int osc_anchor_touch_active(int *last, int kind, int key) {
    if (kind == OSC_ANCHOR_TOUCH_DEADZONE) return 0;
    int id = kind << 16 | (key & 0xffff), moved = kind == OSC_ANCHOR_TOUCH_DPAD || kind == OSC_ANCHOR_TOUCH_STICK, changed = id != *last;
    *last = id;
    return moved || changed;
}
// Level now (1 = normal, rest = rest level). held: a finger is on a stick or
// the d-pad (counts as activity throughout); since: seconds since the last activity.
static inline double osc_anchor_level(double since, int held, double idle, double rest) {
    return idle > 0 && !held && since >= idle ? fmin(1, fmax(0, rest)) : 1;
}
